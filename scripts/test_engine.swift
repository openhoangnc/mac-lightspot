import AppKit
import Foundation
import ServiceManagement
import SQLite3

// MARK: - Test Runner for Lightspot Core Logic
//
// Build & run:
//   swiftc -o /tmp/test_engine scripts/test_engine.swift \
//       Sources/Lightspot/Core/*.swift Sources/Lightspot/System/TerminalLauncher.swift \
//       Sources/Lightspot/System/AutoStartManager.swift Sources/Lightspot/System/SpotlightManager.swift \
//       Sources/Lightspot/System/FirstRunManager.swift Sources/Lightspot/System/SingleInstanceGuard.swift \
//       Sources/Lightspot/System/UpdateManager.swift Sources/Lightspot/System/LegacyNetworkStores.swift \
//       Sources/Lightspot/System/HotkeyManager.swift Sources/Lightspot/System/SystemShortcutConflicts.swift \
//       && /tmp/test_engine

@main
struct TestRunner {
    static func assertEqual<T: Equatable>(_ actual: T?, _ expected: T?, _ message: String = "", file: String = #file, line: Int = #line) {
        if actual != expected {
            print("❌ FAIL [\(line)]: expected \(String(describing: expected)), got \(String(describing: actual)). \(message)")
            exit(1)
        }
    }

    static func assertTrue(_ condition: Bool, _ message: String = "", file: String = #file, line: Int = #line) {
        if !condition {
            print("❌ FAIL [\(line)]: condition was false. \(message)")
            exit(1)
        }
    }

    // MARK: - Helpers

    /// The text a `.copyToClipboard` result would copy, or nil for any other action.
    static func copiedText(_ result: SearchResult?) -> String? {
        if case .copyToClipboard(let text) = result?.action { return text }
        return nil
    }

    /// `FuzzyMatcher.score` consumes pre-tokenized targets so it never allocates on
    /// the search path; the tests build those forms the same way the models do.
    static func score(query: String, target: String) -> Double? {
        let lower = target.lowercased()
        let tokens = lower.split(separator: " ").map(String.init)
        let initials = String(tokens.compactMap { $0.first })
        return FuzzyMatcher.score(
            query: SearchQuery(query),
            targetLower: lower,
            targetTokens: tokens,
            targetInitials: initials
        )
    }

    static func commands(_ list: [String]) -> [ShellCommand] {
        list.map { ShellCommand(command: $0) }
    }

    /// True if the string contains a `"` that is not preceded by a backslash — i.e.
    /// a quote that would close an AppleScript literal early.
    static func containsUnescapedQuote(_ text: String) -> Bool {
        var escaped = false
        for character in text {
            if escaped {
                escaped = false
                continue
            }
            if character == "\\" {
                escaped = true
                continue
            }
            if character == "\"" { return true }
        }
        return false
    }

    @MainActor
    static func main() {
        // Child mode for testSingleInstanceGuard: this binary, re-executed, plays the
        // Lightspot that already holds the lock.
        let arguments = CommandLine.arguments
        if let flag = arguments.firstIndex(of: "--single-instance-holder"), arguments.count > flag + 3 {
            runSingleInstanceHolder(lockPath: arguments[flag + 1], bundleIdentifier: arguments[flag + 2], build: arguments[flag + 3])
        }
        // Child mode for testCleanDevMacInterruptedCleans: a clean that is stopped half way.
        if let flag = arguments.firstIndex(of: "--clean-until-killed"), arguments.count > flag + 1 {
            runCleanUntilKilled(home: arguments[flag + 1])
        }

        // Whatever happens, this run's own fixture folders go at exit.
        atExit { sweepFixtures() }

        print("🧪 Running Lightspot Core Tests...\n")

        // No test may reach 1.1.1.1: any lookup a search triggers gets a fixed answer.
        NetworkInfoProvider.shared.resetPublicIPState(fetcher: { completion in completion("203.0.113.7") })

        // Test 1: Calculator Arithmetic
        print("Testing CalculatorEngine...")
        assertEqual(CalculatorEngine.evaluate("2+2"), "4", "2+2")
        assertEqual(CalculatorEngine.evaluate("10 - 3"), "7", "10 - 3")
        assertEqual(CalculatorEngine.evaluate("4 * 5"), "20", "4 * 5")
        assertEqual(CalculatorEngine.evaluate("100 / 4"), "25", "100 / 4")
        assertEqual(CalculatorEngine.evaluate("2 + 3 * 4"), "14", "Order of operations")
        assertEqual(CalculatorEngine.evaluate("(2 + 3) * 4"), "20", "Parentheses")
        assertEqual(CalculatorEngine.evaluate("2^8"), "256", "Power")
        assertEqual(CalculatorEngine.evaluate("2^10"), CalculatorEngine.evaluate("1024 + 0"), "Power 2^10")
        assertEqual(CalculatorEngine.evaluate("10 % 3"), "1", "Modulo")

        // Test 2: Calculator Functions & Constants
        assertEqual(CalculatorEngine.evaluate("sqrt(144)"), "12", "sqrt(144)")
        assertEqual(CalculatorEngine.evaluate("sqrt(256)"), "16", "sqrt(256)")
        assertEqual(CalculatorEngine.evaluate("abs(-42)"), "42", "abs(-42)")
        assertEqual(CalculatorEngine.evaluate("sin(0)"), "0", "sin(0)")
        assertEqual(CalculatorEngine.evaluate("cos(0)"), "1", "cos(0)")
        assertEqual(CalculatorEngine.evaluate("2pi"), CalculatorEngine.evaluate("2 * pi"), "Implicit multiplication 2pi")

        // Test 3: Calculator Error & Malformed Input Handling
        assertEqual(CalculatorEngine.evaluate("2 / 0"), nil, "Division by zero returns nil")
        assertEqual(CalculatorEngine.evaluate("sqrt(-1)"), nil, "sqrt of negative returns nil")
        assertEqual(CalculatorEngine.evaluate("12 + * 3"), nil, "Malformed syntax returns nil")
        assertEqual(CalculatorEngine.evaluate("hello"), nil, "Plain word returns nil")
        assertEqual(CalculatorEngine.evaluate("safari"), nil, "App name returns nil")
        assertEqual(CalculatorEngine.evaluate("42"), nil, "Single number returns nil (no evaluation needed)")
        print("✅ CalculatorEngine passed all tests!\n")

        // Test 4: Fuzzy Matcher — the tiers are load-bearing (Top Hit uses >= 60)
        print("Testing FuzzyMatcher...")
        assertEqual(score(query: "safari", target: "safari"), 100, "Exact match score")
        assertEqual(score(query: "saf", target: "Safari"), 95, "Prefix match score")
        assertEqual(score(query: "monitor", target: "Activity Monitor"), 85, "Word boundary match")
        assertEqual(score(query: "am", target: "Activity Monitor"), 80, "Initials match")
        assertEqual(score(query: "term", target: "iTerm2"), 65, "Contains match")
        assertEqual(score(query: "ie2", target: "iTerm2"), 40, "Subsequence match")
        assertEqual(score(query: "", target: "Safari"), nil, "Empty query")
        assertEqual(score(query: "xyz123", target: "Safari"), nil, "No match")
        print("✅ FuzzyMatcher passed all tests!\n")

        // Test 5: Settings Provider
        print("Testing SettingsProvider...")
        let displayResults = SettingsProvider.shared.search(SearchQuery("display"))
        assertTrue(!displayResults.isEmpty, "Displays search returns results")
        assertEqual(displayResults.first?.title, "Displays", "Top result for 'display' is Displays")

        let soundResults = SettingsProvider.shared.search(SearchQuery("sound"))
        assertTrue(!soundResults.isEmpty, "Sound search returns results")
        assertEqual(soundResults.first?.title, "Sound", "Top result for 'sound' is Sound")

        let wifiResults = SettingsProvider.shared.search(SearchQuery("wifi"))
        assertTrue(!wifiResults.isEmpty, "Wi-Fi search returns results")
        assertEqual(wifiResults.first?.title, "Wi-Fi", "Top result for 'wifi' is Wi-Fi")

        let darkResults = SettingsProvider.shared.search(SearchQuery("dark"))
        assertTrue(!darkResults.isEmpty, "Dark mode search returns results")
        assertEqual(darkResults.first?.title, "Appearance", "Top result for 'dark' is Appearance")
        print("✅ SettingsProvider passed all tests!\n")

        // Test 6: Quick Actions Provider
        print("Testing QuickActionsProvider...")
        let lockResults = QuickActionsProvider.shared.search(SearchQuery("lock"))
        assertTrue(!lockResults.isEmpty, "Lock search returns results")
        assertEqual(lockResults.first?.title, "Lock Screen", "Top result for 'lock' is Lock Screen")

        let sleepResults = QuickActionsProvider.shared.search(SearchQuery("sleep"))
        assertTrue(!sleepResults.isEmpty, "Sleep search returns results")
        assertEqual(sleepResults.first?.title, "Sleep", "Top result for 'sleep' is Sleep")

        let trashResults = QuickActionsProvider.shared.search(SearchQuery("trash"))
        assertTrue(!trashResults.isEmpty, "Trash search returns results")
        assertEqual(trashResults.first?.title, "Empty Trash", "Top result for 'trash' is Empty Trash")

        let darkActionResults = QuickActionsProvider.shared.search(SearchQuery("toggle dark"))
        assertTrue(!darkActionResults.isEmpty, "Toggle dark search returns results")
        assertEqual(darkActionResults.first?.title, "Toggle Dark Mode", "Top result for 'toggle dark' is Toggle Dark Mode")
        print("✅ QuickActionsProvider passed all tests!\n")

        // Test 7: Web Search Provider
        print("Testing WebSearchProvider...")
        let webResults = WebSearchProvider.shared.search(SearchQuery("swift programming"))
        assertEqual(webResults.count, 1, "Web search returns 1 result")
        assertEqual(webResults.first?.title, "Search Google for 'swift programming'", "Web search format")
        assertEqual(webResults.first?.category, .webSearch, "Web search category")
        print("✅ WebSearchProvider passed all tests!\n")

        testShellHistoryParsing()
        testShellHistoryRanking()
        testTerminalLauncher()

        // Test 11: Search Engine Aggregation & Top Hit
        print("Testing SearchEngine...")
        let engineResults = SearchEngine.shared.searchImmediate(SearchQuery("display"))
        assertTrue(engineResults[.systemSettings] != nil, "SearchEngine includes System Settings")
        // Verify deduplication: Top Hit item is not in systemSettings category
        if let topHit = engineResults[.topHit]?.first, let settingsList = engineResults[.systemSettings] {
            let containsDuplicate = settingsList.contains(where: { $0.title == topHit.title })
            assertTrue(!containsDuplicate, "Top Hit item is not duplicated in systemSettings")
        }
        print("✅ SearchEngine passed all tests!\n")

        testPinnedCommandsStore()
        testSearchRankingAndHistoryManager()
        testCustomCommandsStore()
        testVSCodeProjectsProvider()
        testSettingsBackup()
        testSpotlightShortcutState()
        testSystemShortcutConflicts()
        testUpdateManager()
        testUpdateHandOver()
        testPublicIPLookupIsOnDemand()
        testHistoryDoesNotPersistCopiedContent()
        testBareClipListsLatestEntries()
        testHistoryDoesNotRecordProcessKills()
        testSingleInstanceGuard()
        testLegacyNetworkStores()
        testSettingsSearchTerms()
        testSystemSettingsOpener()
        testCleanDevMacRules()
        testCleanDevMacEngine()
        testCleanDevMacUserFolder()
        testCleanDevMacProvider()
        testCleanDevMacArchivedSessions()
        testCleanDevMacInterruptedCleans()
        testToolInstallers()
        testMacTweaks()
        testCleanDevMacRepoScan()
        runMacTweaksTests()
        runIntelligenceTests()
        runSettingsTests()
        runBackgroundItemsTests()

        print("🎉 ALL TESTS PASSED SUCCESSFULLY! 100% VERIFIED.")
    }

    // MARK: - Test 8: zsh history parsing

    static func testShellHistoryParsing() {
        print("Testing ShellHistoryProvider parsing...")

        // EXTENDED_HISTORY entries, a plain entry, and a `\`-continued multi-line entry.
        let sample = """
        : 1700000000:0;git status
        : 1700000001:12;git commit -m "fix: quoting"
        ls -la
        : not a timestamp;kept verbatim
        echo a; echo b
        : 1700000002:0;echo one \\
        two
        """

        let parsed = ShellHistoryProvider.parseCommands(from: sample)
        assertEqual(parsed.count, 6, "All six entries parse")
        assertEqual(parsed.first, "git status", "EXTENDED_HISTORY prefix is stripped")
        assertEqual(parsed[1], "git commit -m \"fix: quoting\"", "Quotes and colons inside a command survive")
        assertEqual(parsed[2], "ls -la", "Plain (non-extended) lines are kept")
        assertEqual(parsed[3], ": not a timestamp;kept verbatim", "Timestamp look-alikes are left alone")
        assertEqual(parsed[4], "echo a; echo b", "A semicolon in a plain command is not a timestamp separator")
        assertEqual(parsed[5], "echo one \ntwo", "Backslash continuation rejoins into one command")

        // A tail read starts mid-file, so the first fragment is not a real command.
        let truncated = ShellHistoryProvider.parseCommands(from: sample, dropFirstLine: true)
        assertEqual(truncated.count, 5, "Partial first line is dropped on a truncated read")
        assertEqual(truncated.first, "git commit -m \"fix: quoting\"", "Parsing resumes at the first whole line")

        assertEqual(ShellHistoryProvider.stripTimestamp(": 1700000000:0;ls"), "ls", "stripTimestamp strips a valid header")
        assertEqual(ShellHistoryProvider.stripTimestamp("ls -la"), "ls -la", "stripTimestamp leaves plain lines alone")
        assertEqual(ShellHistoryProvider.stripTimestamp(": abc:0;ls"), ": abc:0;ls", "stripTimestamp requires numeric fields")

        // zsh metafication: 0x83 escapes the following byte with XOR 32. "é" is C3 A9.
        let metafied = Data([0x83, 0xE3, 0x83, 0x89])
        assertEqual(ShellHistoryProvider.unmetafy(metafied), "é", "Metafied UTF-8 is restored")
        assertEqual(ShellHistoryProvider.unmetafy(Data("git status".utf8)), "git status", "ASCII passes through unmetafy")

        // Newest-first de-duplication.
        let entries = ShellHistoryProvider.dedupedEntries(from: ["ls", "git status", "ls"], limit: 10)
        assertEqual(entries.count, 2, "Duplicate commands collapse")
        assertEqual(entries.first?.command, "ls", "Most recent occurrence wins")
        assertEqual(entries.last?.command, "git status", "Older unique command follows")
        assertEqual(ShellHistoryProvider.dedupedEntries(from: ["a1", "b2", "c3"], limit: 2).count, 2, "Entry limit is honoured")

        // Pre-computed match forms and single-line display.
        let multiline = ShellCommand(command: "echo one \ntwo")
        assertEqual(multiline.displayTitle, "echo one ⏎ two", "Multi-line commands render on one line")
        assertEqual(ShellCommand(command: "docker compose up").initials, "dcu", "Initials are pre-computed")

        print("✅ ShellHistoryProvider parsing passed all tests!\n")
    }

    // MARK: - Test 9: history ranking

    static func testShellHistoryRanking() {
        print("Testing ShellHistoryProvider ranking...")

        // History is newest-first, exactly as `dedupedEntries` returns it.
        let history = commands(["git status", "git commit", "docker compose up"])

        let gitResults = ShellHistoryProvider.search(SearchQuery("git"), pinned: [], history: history)
        assertEqual(gitResults.count, 2, "Only matching commands are returned")
        assertEqual(gitResults.first?.title, "git status", "The more recent of two equal-tier matches ranks first")
        assertEqual(gitResults.first?.category, .shellHistory, "History results carry the shell history category")
        assertEqual(gitResults.first?.isPinned, false, "Unpinned by default")
        if case .runInTerminal(let command)? = gitResults.first?.action {
            assertEqual(command, "git status", "Action carries the raw command")
        } else {
            assertTrue(false, "History result must carry a .runInTerminal action")
        }

        // Single-character queries would match nearly everything.
        assertEqual(ShellHistoryProvider.search(SearchQuery("g"), pinned: [], history: history).count, 0, "Single-character queries are ignored")
        assertEqual(ShellHistoryProvider.search(SearchQuery(""), pinned: [], history: history).count, 0, "Empty query returns nothing")

        // Substring (65) is the quality bar; a subsequence-only match (40) is noise.
        assertEqual(ShellHistoryProvider.search(SearchQuery("ompose"), pinned: [], history: history).count, 1, "Substring matches are kept")
        assertEqual(ShellHistoryProvider.search(SearchQuery("dcu"), pinned: [], history: history).count, 1, "Initials matches are kept")
        assertEqual(ShellHistoryProvider.search(SearchQuery("dku"), pinned: [], history: history).count, 0, "Subsequence-only matches are dropped")

        // Pins outrank everything else and are never listed twice.
        let pinned = commands(["git commit"])
        let pinnedResults = ShellHistoryProvider.search(SearchQuery("git"), pinned: pinned, history: history)
        assertEqual(pinnedResults.count, 2, "A pinned command is not duplicated by its history copy")
        assertEqual(pinnedResults.first?.title, "git commit", "Pinned matches sort first")
        assertEqual(pinnedResults.first?.isPinned, true, "Pinned flag is set on the result")
        assertEqual(pinnedResults.first?.subtitle, "Pinned · Run in Terminal", "Pinned rows are labelled")

        // A pin stays searchable after it has aged out of the history file.
        let orphanPin = ShellHistoryProvider.search(SearchQuery("terraform"), pinned: commands(["terraform apply"]), history: history)
        assertEqual(orphanPin.count, 1, "Pins are searched independently of the history file")

        print("✅ ShellHistoryProvider ranking passed all tests!\n")
    }

    // MARK: - Test 10: Terminal command escaping

    static func testTerminalLauncher() {
        print("Testing TerminalLauncher escaping...")

        assertEqual(TerminalLauncher.escapeForAppleScriptLiteral("git status"), "git status", "Plain commands are unchanged")
        assertEqual(TerminalLauncher.escapeForAppleScriptLiteral("echo \"hi\""), "echo \\\"hi\\\"", "Double quotes are escaped")
        assertEqual(TerminalLauncher.escapeForAppleScriptLiteral("a\\b"), "a\\\\b", "Backslashes are doubled")
        assertEqual(TerminalLauncher.escapeForAppleScriptLiteral("a\nb"), "a\\nb", "Newlines become the \\n escape")
        assertEqual(TerminalLauncher.escapeForAppleScriptLiteral("a\tb"), "a\\tb", "Tabs become the \\t escape")
        assertEqual(TerminalLauncher.escapeForAppleScriptLiteral("a\u{07}b"), "ab", "Other control characters are dropped")

        // The whole point: a quote in the command must not terminate the literal and
        // let the rest of the command run as AppleScript.
        let hostile = "\"\nactivate\ndo script \"rm -rf /"
        let literal = TerminalLauncher.escapeForAppleScriptLiteral(hostile)
        let script = TerminalLauncher.script(for: hostile)
        assertTrue(!containsUnescapedQuote(literal), "The escaped literal cannot terminate the AppleScript string")
        assertTrue(script.contains("do script \"\(literal)\""), "The command is embedded as one escaped literal")
        assertTrue(script.hasSuffix("end tell"), "Script is well formed")

        // Terminal not running: `activate` (or `do script` alone) starts it with its
        // startup window, and `do script` opens a second one beside it.
        let plain = TerminalLauncher.script(for: "git status")
        let steps = plain.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        assertEqual(steps, ["tell application \"Terminal\"", "launch", "do script \"git status\"", "activate", "end tell"],
                    "Terminal is launched without its startup window, then runs the command, then comes forward")

        // Flag-driven terminals exec their program directly, so a multi-word command
        // must reach them wrapped in a shell, as one argument.
        let program = TerminalLauncher.shellCommandArguments(for: "git status # mine", shell: "/bin/zsh")
        assertEqual(program, ["/bin/zsh", "-l", "-i", "-c", "git status # mine\nexec '/bin/zsh' -l"],
                    "Command runs in an interactive login shell, then the window keeps a shell")
        assertEqual(TerminalLauncher.shellQuoted("it's"), "'it'\\''s'", "Single quotes survive shell quoting")

        assertEqual(TerminalLauncher.openArguments(for: .ghostty, command: "git status", shell: "/bin/zsh"),
                    ["-n", "-b", "com.mitchellh.ghostty", "--args", "-e"] + TerminalLauncher.shellCommandArguments(for: "git status", shell: "/bin/zsh"),
                    "Ghostty: -e then the shell argv")
        assertEqual(TerminalLauncher.openArguments(for: .alacritty, command: "git status", shell: "/bin/zsh"),
                    ["-n", "-b", "org.alacritty", "--args", "-e"] + TerminalLauncher.shellCommandArguments(for: "git status", shell: "/bin/zsh"),
                    "Alacritty: -e then the shell argv")
        assertEqual(TerminalLauncher.openArguments(for: .kitty, command: "git status", shell: "/bin/zsh"),
                    ["-n", "-b", "net.kovidgoyal.kitty", "--args"] + TerminalLauncher.shellCommandArguments(for: "git status", shell: "/bin/zsh"),
                    "kitty: the program is positional (kitty documents no -e)")
        assertEqual(TerminalLauncher.openArguments(for: .wezterm, command: "git status", shell: "/bin/zsh"),
                    ["-n", "-b", "com.github.wez.wezterm", "--args", "start", "--"] + TerminalLauncher.shellCommandArguments(for: "git status", shell: "/bin/zsh"),
                    "WezTerm: start -- then the shell argv")
        for option in [TerminalAppOption.terminal, .iterm2, .warp] {
            assertEqual(TerminalLauncher.openArguments(for: option, command: "ls", shell: "/bin/zsh"), nil,
                        "\(option.displayName) is not driven through open --args")
        }
        for option in TerminalAppOption.allCases {
            if let arguments = TerminalLauncher.openArguments(for: option, command: "ls", shell: "/bin/zsh") {
                // Without -n, `open` only activates a running app and drops --args.
                assertEqual(arguments.first, "-n", "\(option.displayName) launches a new instance so its arguments arrive")
            }
        }

        // Run the wrapper for real: the multi-word command executes, and the trailing
        // `# comment` does not swallow the hand-off to the follow-up shell, which then
        // reads its commands from stdin here.
        let shellRun = Process()
        shellRun.executableURL = URL(fileURLWithPath: "/bin/sh")
        shellRun.arguments = Array(TerminalLauncher.shellCommandArguments(for: "echo lightspot ran # trailing", shell: "/bin/sh").dropFirst())
        let shellIn = Pipe()
        let shellOut = Pipe()
        shellRun.standardInput = shellIn
        shellRun.standardOutput = shellOut
        shellRun.standardError = FileHandle.nullDevice
        do {
            try shellRun.run()
            shellIn.fileHandleForWriting.write("echo lightspot after\n".data(using: .utf8)!)
            try? shellIn.fileHandleForWriting.close()
            let output = String(data: shellOut.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            shellRun.waitUntilExit()
            assertTrue(output.contains("lightspot ran"), "The multi-word command ran (got: \(output))")
            assertTrue(output.contains("lightspot after"), "The window's follow-up shell started after the command (got: \(output))")
        } catch {
            print("❌ FAIL: could not run /bin/sh: \(error)")
            exit(1)
        }

        // Warp cannot be told to run a command, so commands go to Apple Terminal.
        let terminalKey = "lightspot_terminal_app"
        let savedTerminal = UserDefaults.standard.string(forKey: terminalKey)
        TerminalLauncher.currentTerminal = .warp
        assertEqual(TerminalLauncher.commandTerminal, .terminal, "Warp runs commands in Apple Terminal")
        TerminalLauncher.currentTerminal = .terminal
        assertEqual(TerminalLauncher.commandTerminal, .terminal, "Apple Terminal runs its own commands")
        if let savedTerminal {
            UserDefaults.standard.set(savedTerminal, forKey: terminalKey)
        } else {
            UserDefaults.standard.removeObject(forKey: terminalKey)
        }

        assertEqual(TerminalLauncher.warpNewTabURL(path: "/tmp/a&b=c d")?.absoluteString,
                    "warp://action/new_tab?path=/tmp/a%26b%3Dc%20d", "Warp folder URL escapes query delimiters")

        print("✅ TerminalLauncher passed all tests!\n")
    }

    // MARK: - Test 12: pinned command store + engine integration

    static func testPinnedCommandsStore() {
        print("Testing PinnedCommandsStore...")

        let store = PinnedCommandsStore.shared
        let existing = store.commands()
        for command in existing { store.unpin(command) }

        let alpha = "lightspot-selftest-alpha --flag"
        let beta = "lightspot-selftest-beta --flag"

        store.pin(alpha)
        store.pin(beta)
        assertEqual(store.commands(), [beta, alpha], "Newly pinned commands go to the top")
        assertTrue(store.isPinned(alpha), "isPinned finds a pinned command")
        assertTrue(!store.isPinned("never pinned"), "isPinned rejects an unpinned command")

        store.pin(alpha)
        assertEqual(store.commands().count, 2, "Pinning twice is a no-op")

        store.move(from: 0, offset: 1)
        assertEqual(store.commands(), [alpha, beta], "Moving down reorders the list")
        store.move(from: 0, offset: -5)
        assertEqual(store.commands(), [alpha, beta], "Moves are clamped to the list bounds")

        assertEqual(store.toggle(alpha), false, "Toggling a pinned command unpins it")
        assertEqual(store.commands(), [beta], "Unpinned command is gone")
        assertEqual(store.toggle(alpha), true, "Toggling again re-pins it")

        // Engine integration: a pinned command is searchable with no history file, and
        // it is promoted to the Top Hit because it is an intentional user pin.
        let grouped = SearchEngine.shared.searchImmediate(SearchQuery("lightspot-selftest-alpha"))
        assertEqual(grouped[.topHit]?.count, 1, "Pinned command is promoted to Top Hit")
        assertEqual(grouped[.topHit]?.first?.title, alpha, "…as the pinned command itself")
        assertEqual(grouped[.shellHistory]?.count, nil, "Top Hit item is not duplicated in shellHistory")

        // Clean up so repeat runs start from an empty list.
        store.unpin(alpha)
        store.unpin(beta)
        for command in existing.reversed() { store.pin(command) }
        assertEqual(store.commands().count, existing.count, "Pre-existing pins are restored")

        print("✅ PinnedCommandsStore passed all tests!\n")
    }

    // MARK: - Test 13: search ranking & history manager

    static func testSearchRankingAndHistoryManager() {
        print("Testing SearchRanking and SearchHistoryManager...")

        let manager = SearchHistoryManager.shared
        manager.reset()

        let testAppId = "app-com.test.terminal"
        let now = Date()

        // 1. Fresh state: zero boost
        let initialBoost = manager.rankingBoost(for: testAppId, query: SearchQuery("term"), now: now)
        assertEqual(initialBoost, 0.0, "Unselected item has 0 boost")

        // 2. Record single selection for keyword "term"
        manager.recordSelection(
            itemId: testAppId,
            title: "Terminal Test",
            subtitle: "Application",
            category: .applications,
            iconType: .systemSymbol(name: "terminal"),
            action: .launchApp(path: "/Applications/Terminal.app"),
            query: "term",
            date: now
        )

        // Exact same keyword boost
        let exactBoost = manager.rankingBoost(for: testAppId, query: SearchQuery("term"), now: now)
        assertTrue(exactBoost >= 38.0 && exactBoost <= 39.0, "Exact same keyword produces ~38.5 boost (20 keyword + 15 recency + 3.5 freq)")

        // Different keyword: no same-keyword bonus, only recency + frequency
        let diffBoost = manager.rankingBoost(for: testAppId, query: SearchQuery("other"), now: now)
        assertTrue(diffBoost >= 18.0 && diffBoost <= 19.0, "Different keyword has no same-keyword bonus (~18.5)")
        assertTrue(exactBoost > diffBoost + 19.0, "Same keyword outscores different keyword by ~20 points")

        // Prefix keyword match: query "te" is prefix of "term"
        let prefixBoost = manager.rankingBoost(for: testAppId, query: SearchQuery("te"), now: now)
        assertTrue(prefixBoost > diffBoost, "Prefix of keyword gets partial keyword bonus")
        assertTrue(exactBoost > prefixBoost, "Exact keyword match beats prefix keyword match")

        // 3. Frequency boost with multiple selections
        for _ in 1...4 {
            manager.recordSelection(
                itemId: testAppId,
                title: "Terminal Test",
                subtitle: "Application",
                category: .applications,
                iconType: .systemSymbol(name: "terminal"),
                action: .launchApp(path: "/Applications/Terminal.app"),
                query: "term",
                date: now
            )
        }
        let multiBoost = manager.rankingBoost(for: testAppId, query: SearchQuery("term"), now: now)
        assertTrue(multiBoost > exactBoost + 5.0, "5 selections increase boost significantly over 1 selection")

        // 4. Recency decay over time
        let twoDaysLater = now.addingTimeInterval(86400 * 2)
        let decayedBoost = manager.rankingBoost(for: testAppId, query: SearchQuery("term"), now: twoDaysLater)
        assertTrue(decayedBoost < multiBoost, "Boost decays over time")

        let thirtyDaysLater = now.addingTimeInterval(86400 * 30)
        let staleBoost = manager.rankingBoost(for: testAppId, query: SearchQuery("term"), now: thirtyDaysLater)
        assertTrue(staleBoost < decayedBoost, "Boost continues decaying over 30 days")

        // 5. History entries inspection and deletion
        let entries = manager.entries()
        assertEqual(entries.count, 1, "History has 1 entry for this query/item pair")
        assertEqual(entries.first?.itemId, testAppId, "History records correct itemId")
        assertEqual(entries.first?.query, "term", "History records query")
        assertEqual(entries.first?.selectionCount, 5, "History records selection count 5")

        if let entryId = entries.first?.id {
            manager.deleteEntry(id: entryId)
            assertEqual(manager.entries().count, 0, "deleteEntry removes the item from history")
        }

        manager.clearHistory()
        assertEqual(manager.entries().count, 0, "clearHistory empties history entries")
        assertEqual(manager.rankingBoost(for: testAppId, query: SearchQuery("term"), now: now), 0.0, "clearHistory resets ranking boosts to 0")

        print("✅ SearchRanking and SearchHistoryManager passed all tests!\n")
    }

    // MARK: - Test 26: public IP lookup only when asked for

    /// Polls until `condition` holds or two seconds pass; lookups finish on a background queue.
    static func waitUntil(_ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while !condition() && Date() < deadline {
            usleep(1_000)
        }
        return condition()
    }

    static func testPublicIPLookupIsOnDemand() {
        print("Testing public IP lookup is on demand...")
        let network = NetworkInfoProvider.shared
        let qa = QuickActionsProvider.shared
        let ipId = "action-ip-address"

        let gate = DispatchSemaphore(value: 0)
        network.resetPublicIPState(fetcher: { completion in
            gate.wait()
            completion("203.0.113.7")
        })
        assertEqual(network.publicIPState(), .notRequested, "Nothing is looked up before it is asked for")

        // The decision itself: the query must name the IP and match strongly.
        assertTrue(QuickActionsProvider.queryAsksForPublicIP(SearchQuery("ip"), score: 95), "'ip' asks for the IP")
        assertTrue(QuickActionsProvider.queryAsksForPublicIP(SearchQuery("My IP"), score: 95), "'My IP' asks for the IP")
        assertTrue(QuickActionsProvider.queryAsksForPublicIP(SearchQuery("ipv4"), score: 95), "'ipv4' asks for the IP")
        assertTrue(!QuickActionsProvider.queryAsksForPublicIP(SearchQuery("ip s"), score: 40), "A subsequence match is not enough")
        assertTrue(!QuickActionsProvider.queryAsksForPublicIP(SearchQuery("lo"), score: 90.25), "A keyword prefix without 'ip' is not enough")
        assertTrue(!QuickActionsProvider.queryAsksForPublicIP(SearchQuery("local ip"), score: 95), "'local ip' does not ask for the public IP")

        // Loose matches still show the row with the local IP, but send nothing.
        for query in ["i", "lo", "loc", "ad", "address", "network", "my", "pu", "public", "local ip", "ipa"] {
            let row = qa.search(SearchQuery(query)).first { $0.id == ipId }
            if let row {
                assertTrue(row.subtitle.hasPrefix("Local: "), "'\(query)' shows the local IP")
                assertTrue(!row.subtitle.contains("Fetching"), "'\(query)' does not claim a lookup")
            }
        }
        for query in ["i", "lo", "ad", "network", "local ip"] {
            assertTrue(qa.search(SearchQuery(query)).contains { $0.id == ipId }, "'\(query)' matches the IP row, so the check above is meaningful")
        }
        _ = SearchEngine.shared.searchImmediate(SearchQuery("lo"))
        assertEqual(network.lookupCount, 0, "Loose matches never contact the network")

        // A query that names the IP starts one background lookup; the row says so.
        let fetching = qa.search(SearchQuery("my ip")).first { $0.id == ipId }
        assertTrue(fetching?.subtitle.contains("Public: Fetching...") == true, "Strong match shows Fetching...")
        assertTrue(fetching?.subtitle.hasPrefix("Local: ") == true, "Local IP shows while the lookup runs")
        assertEqual(network.lookupCount, 1, "Strong match starts a lookup")
        if case .runQuickAction(let script, _)? = fetching?.action {
            assertEqual(script, "internal:copy-ip", "IP row action carries no address")
        } else {
            assertTrue(false, "IP row action is the internal:copy-ip quick action")
        }

        _ = qa.search(SearchQuery("ip"))
        _ = qa.search(SearchQuery("ip address"))
        assertEqual(network.lookupCount, 1, "Keystrokes during a lookup share it")

        gate.signal()
        assertTrue(waitUntil { network.cachedPublicIPv4Address() != nil }, "Lookup completes")
        let done = qa.search(SearchQuery("ip")).first { $0.id == ipId }
        assertTrue(done?.subtitle.contains("Public: 203.0.113.7") == true, "Row shows the looked-up address")
        let loose = qa.search(SearchQuery("lo")).first { $0.id == ipId }
        assertTrue(loose?.subtitle.contains("Public: 203.0.113.7") == true, "A cached address is shown without a lookup")
        assertEqual(network.lookupCount, 1, "A fresh address is not looked up again")

        // Failure: the row says so, typing does not retry, ↵ (force) does.
        network.resetPublicIPState(fetcher: { completion in completion(nil) })
        _ = qa.search(SearchQuery("ip"))
        assertTrue(waitUntil { network.publicIPState() == .unavailable }, "Failed lookup is reported")
        let failed = qa.search(SearchQuery("ip")).first { $0.id == ipId }
        assertTrue(failed?.subtitle.contains("Public: Unavailable") == true, "Row shows Unavailable after a failure")
        assertEqual(network.lookupCount, 1, "Typing does not retry inside the backoff")
        let retried = DispatchSemaphore(value: 0)
        network.requestPublicIPv4Address(force: true) { _ in retried.signal() }
        assertTrue(retried.wait(timeout: .now() + 2) == .success, "Forced lookup reports back")
        assertEqual(network.lookupCount, 2, "↵ retries despite the backoff")

        assertTrue(NetworkInfoProvider.isPlausibleIPAddress("203.0.113.7"), "IPv4 is accepted")
        assertTrue(NetworkInfoProvider.isPlausibleIPAddress("2001:db8::1"), "IPv6 is accepted")
        assertTrue(!NetworkInfoProvider.isPlausibleIPAddress("<html>login</html>"), "A captive portal page is rejected")
        assertTrue(!NetworkInfoProvider.isPlausibleIPAddress(""), "Empty body is rejected")

        // Cloudflare's trace page: only the `ip=` line's value, and only when it is an address.
        let trace = "fl=410f538\nh=1.1.1.1\nip=203.0.113.7\nts=1793897181.000\nvisit_scheme=https\nuag=Lightspot\ncolo=SIN\nloc=VN\ntls=TLSv1.3\n"
        assertEqual(NetworkInfoProvider.ipFromTrace(trace), "203.0.113.7", "Trace page yields its ip= line")
        assertEqual(NetworkInfoProvider.ipFromTrace("h=1.1.1.1\r\nip=198.51.100.4\r\nloc=VN\r\n"), "198.51.100.4", "CRLF trace page is read")
        assertEqual(NetworkInfoProvider.ipFromTrace("ip=2001:db8::1\n"), "2001:db8::1", "IPv6 trace answer is accepted")
        assertTrue(NetworkInfoProvider.ipFromTrace("fl=1\nh=1.1.1.1\nloc=VN\n") == nil, "Trace page without ip= is rejected")
        assertTrue(NetworkInfoProvider.ipFromTrace("<html><body>Sign in to Wi-Fi</body></html>") == nil, "Captive portal page is rejected")
        assertTrue(NetworkInfoProvider.ipFromTrace("ip=<script>x</script>\n") == nil, "A non-address ip= value is rejected")
        assertTrue(NetworkInfoProvider.ipFromTrace("vip=203.0.113.7\n") == nil, "Only a line starting with ip= counts")
        assertTrue(NetworkInfoProvider.ipFromTrace("") == nil, "Empty trace page is rejected")

        network.resetPublicIPState(fetcher: { completion in completion("203.0.113.7") })
        print("✅ Public IP lookup passed all tests!\n")
    }

    // MARK: - Test 27: search history never stores copied content

    static func testHistoryDoesNotPersistCopiedContent() {
        print("Testing search history does not persist copied content...")
        let history = SearchHistoryManager.shared
        history.reset()
        let secret = "eyJhbGciOiJIUzI1NiJ9.c2VjcmV0LXBheWxvYWQ.signature"

        // Clipboard history: not recorded at all.
        let clip = ClipboardHistoryManager.shared
        clip.clearHistory()
        clip.addEntry(content: secret)
        let clipResult = clip.search(SearchQuery("clip eyj")).first
        assertEqual(clipResult?.category, .clipboard, "Clipboard search yields a clipboard result")
        if let clipResult {
            history.recordSelection(result: clipResult, query: "clip eyj")
            assertTrue(history.itemRecord(for: clipResult.id) == nil, "Clipboard selection leaves no ranking stats")
        }
        clip.clearHistory()

        // Dev tools and calculator: derived from the query, not recorded at all.
        let devResults = DevToolsProvider.shared.search(SearchQuery("sha256 \(secret)"))
            + DevToolsProvider.shared.search(SearchQuery("b64 \(secret)"))
        assertTrue(!devResults.isEmpty, "Dev tools produce results to select")
        for result in devResults {
            history.recordSelection(result: result, query: "sha256 \(secret)")
            assertTrue(history.itemRecord(for: result.id) == nil, "\(result.id) leaves no ranking stats")
        }
        if let dev = devResults.first {
            let promoted = SearchResult(
                id: "top-\(dev.id)", title: dev.title, subtitle: dev.subtitle, iconType: dev.iconType,
                category: .topHit, score: dev.score, action: dev.action, promotedFrom: .devTools
            )
            history.recordSelection(result: promoted, query: secret)
            assertTrue(history.itemRecord(for: dev.id) == nil, "A dev tool promoted to Top Hit is not recorded either")
        }
        let calc = SearchEngine.shared.searchImmediate(SearchQuery("1337*42"))[.calculator]?.first
        assertTrue(calc != nil, "Calculator produces a result to select")
        if let calc {
            history.recordSelection(result: calc, query: "1337*42")
            assertTrue(history.itemRecord(for: calc.id) == nil, "Calculator selection leaves no ranking stats")
        }
        assertTrue(history.entries().isEmpty, "Clipboard, dev tools and calculator leave no history entries")

        // Other copy results keep ranking stats, but no entry holding the copied text.
        history.recordSelection(
            itemId: "snippet-test",
            title: "Signature",
            subtitle: secret,
            category: .snippets,
            iconType: .systemSymbol(name: "text.quote"),
            action: .copyToClipboard(secret),
            query: "sig"
        )
        assertEqual(history.itemRecord(for: "snippet-test")?.totalCount, 1, "Snippet selection keeps ranking stats")
        assertTrue(history.rankingBoost(for: "snippet-test", query: SearchQuery("sig")) > 0, "Snippet still gets its ranking boost")
        assertTrue(history.entries().isEmpty, "Snippet selection stores no replayable entry")
        assertEqual(SearchHistoryManager.retention(itemId: "system-hud", category: .quickActions, action: .copyToClipboard("CPU ...")),
                    .statsOnly, "Hardware HUD keeps stats only")

        // The IP row is replayable, but stored without the addresses in its live subtitle.
        let ipRow = SearchResult(
            id: "top-action-ip-address", title: "IP Address",
            subtitle: "Local: 192.0.2.10 · Public: 203.0.113.7 · Press ↵ to copy",
            iconType: .systemSymbol(name: "network"), category: .topHit, score: 95,
            action: .runQuickAction(script: "internal:copy-ip", usesOsascript: false), promotedFrom: .quickActions
        )
        history.recordSelection(result: ipRow, query: "ip")
        let ipEntry = history.entries().first
        assertEqual(ipEntry?.itemId, "action-ip-address", "IP Address selection is recorded")
        assertTrue(ipEntry?.subtitle.contains("203.0.113.7") == false, "History subtitle omits the public IP")
        assertTrue(ipEntry?.subtitle.contains("192.0.2.10") == false, "History subtitle omits the local IP")

        // What reached UserDefaults (persisted asynchronously) holds none of it.
        let key = "lightspot_search_history"
        assertTrue(waitUntil {
            UserDefaults.standard.data(forKey: key).map { String(decoding: $0, as: UTF8.self).contains("action-ip-address") } ?? false
        }, "History was persisted")
        let stored = UserDefaults.standard.data(forKey: key).map { String(decoding: $0, as: UTF8.self) } ?? ""
        assertTrue(!stored.contains("eyJhbGciOiJIUzI1NiJ9"), "Persisted history holds no copied secret")
        assertTrue(!stored.contains("1337"), "Persisted history holds no calculator input")
        if let calcTitle = calc?.title {
            assertTrue(!stored.contains(calcTitle), "Persisted history holds no calculator output")
        }
        assertTrue(!stored.contains("203.0.113.7"), "Persisted history holds no public IP")

        // History written by an earlier version (or restored from its backup) is scrubbed.
        let legacyCopy = SearchHistoryEntry(
            itemId: "dev-jwt-abc", query: "jwt \(secret)", title: secret, subtitle: "JWT",
            category: .devTools, iconType: .systemSymbol(name: "key"), action: .copyToClipboard(secret)
        )
        let legacySnippet = SearchHistoryEntry(
            itemId: "snippet-old", query: "sig", title: "Signature", subtitle: "Signature",
            category: .snippets, iconType: .systemSymbol(name: "text.quote"), action: .copyToClipboard(secret)
        )
        let legacyIP = SearchHistoryEntry(
            itemId: "action-ip-address", query: "ip", title: "IP Address",
            subtitle: "Local: 192.0.2.10 · Public: 203.0.113.7 · Press ↵ to copy",
            category: .quickActions, iconType: .systemSymbol(name: "network"),
            action: .runQuickAction(script: "internal:copy-ip", usesOsascript: false)
        )
        let legacyApp = SearchHistoryEntry(
            itemId: "app-com.apple.Terminal", query: "term", title: "Terminal", subtitle: "Application",
            category: .applications, iconType: .systemSymbol(name: "terminal"), action: .launchApp(path: "/System/Applications/Utilities/Terminal.app")
        )
        let usage = ItemUsageRecord(totalCount: 1, lastSelected: Date())
        history.restore(
            entries: [legacyCopy, legacySnippet, legacyIP, legacyApp],
            stats: ["calc-1337*42": usage, "dev-jwt-abc": usage, "clip-123": usage, "snippet-old": usage, "app-com.apple.Terminal": usage]
        )
        let restored = history.entries()
        assertEqual(restored.map(\.itemId), ["action-ip-address", "app-com.apple.Terminal"], "Only replayable, content-free entries survive")
        assertTrue(restored.first?.subtitle.contains("203.0.113.7") == false, "Legacy IP subtitle is rewritten")
        assertTrue(history.itemRecord(for: "calc-1337*42") == nil, "Legacy calculator stats are dropped")
        assertTrue(history.itemRecord(for: "dev-jwt-abc") == nil, "Legacy dev-tools stats are dropped")
        assertTrue(history.itemRecord(for: "clip-123") == nil, "Legacy clipboard stats are dropped")
        assertTrue(history.itemRecord(for: "snippet-old") != nil, "Snippet ranking stats are kept")
        assertTrue(history.itemRecord(for: "app-com.apple.Terminal") != nil, "App ranking stats are kept")

        history.reset()
        print("✅ Search history privacy passed all tests!\n")
    }

    // MARK: - Test 28: bare `clip` lists the clipboard

    static func testBareClipListsLatestEntries() {
        print("Testing bare clip lists latest clipboard entries...")
        let clip = ClipboardHistoryManager.shared
        clip.clearHistory()
        for index in 1...10 {
            clip.addEntry(content: "Lightspot bare clip entry \(index)")
        }

        for query in ["clip", "Clip", "clipboard", "clip "] {
            let results = clip.search(SearchQuery(query))
            assertEqual(results.count, 8, "'\(query)' lists the latest 8 entries")
            assertEqual(results.first?.title, "Lightspot bare clip entry 10", "'\(query)' lists the newest entry first")
            assertTrue(results.allSatisfy { $0.category == .clipboard && $0.score == 95 }, "'\(query)' rows are clipboard rows at 95")
        }

        let filtered = clip.search(SearchQuery("clip entry 7"))
        assertEqual(filtered.first?.title, "Lightspot bare clip entry 7", "'clip <text>' still filters the entries")

        clip.clearHistory()
        assertTrue(clip.search(SearchQuery("clip")).isEmpty, "Bare clip with an empty clipboard history shows nothing")
        print("✅ Bare clip passed all tests!\n")
    }

    // MARK: - Test 31: process kills are never replayable from history

    static func testHistoryDoesNotRecordProcessKills() {
        print("Testing search history does not record process kills...")
        let history = SearchHistoryManager.shared
        history.reset()

        // A real `kill <pid>` result, as selected and as promoted to Top Hit.
        // Deliberately not this process's own PID: ProcessKillerProvider refuses to
        // offer killing Lightspot itself (`isProtected`), so a short-lived child
        // stands in for a real, killable target.
        let victim = Process()
        victim.executableURL = URL(fileURLWithPath: "/bin/sleep")
        victim.arguments = ["30"]
        try? victim.run()
        let pid = victim.processIdentifier
        assertTrue(pid > 1 && pid != getpid(), "The stand-in target is a real, unprotected PID")
        let pidResult = ProcessKillerProvider.shared.search(SearchQuery("kill \(pid)"))
            .first { $0.id == "kill-pid-\(pid)" }
        assertTrue(pidResult != nil, "kill <pid> yields a kill-pid result")
        if let pidResult {
            history.recordSelection(result: pidResult, query: "kill \(pid)")
            let promoted = SearchResult(
                id: "top-\(pidResult.id)", title: pidResult.title, subtitle: pidResult.subtitle,
                iconType: pidResult.iconType, category: .topHit, score: pidResult.score,
                action: pidResult.action, promotedFrom: .quickActions
            )
            history.recordSelection(result: promoted, query: "kill \(pid)")
            assertTrue(history.itemRecord(for: pidResult.id) == nil, "kill-pid selection leaves no ranking stats")
        }

        // The other process-killer ids, and a force kill.
        for id in ["kill-app-4242", "kill-cli-4242", "kill-port-3000-4242"] {
            history.recordSelection(
                itemId: id, title: "Kill node", subtitle: "PID: 4242", category: .quickActions,
                iconType: .systemSymbol(name: "terminal.fill"),
                action: .killProcess(pid: 4242, name: "node", force: id == "kill-cli-4242"),
                query: "kill node"
            )
            assertTrue(history.itemRecord(for: id) == nil, "\(id) selection leaves no ranking stats")
        }
        assertEqual(SearchHistoryManager.retention(itemId: "renamed-kill", category: .quickActions,
                                                   action: .killProcess(pid: 4242, name: "node", force: false)),
                    HistoryRetention.none, "Any kill action is unrecorded, whatever its id")
        assertTrue(history.entries().isEmpty, "Process kills leave no replayable history entry")

        // The `kill` hint carries no PID and keeps its ranking stats.
        let hint = ProcessKillerProvider.shared.search(SearchQuery("kill")).first
        assertEqual(hint?.id, "kill-hint", "Bare kill yields the hint row")
        if let hint {
            history.recordSelection(result: hint, query: "kill")
            assertEqual(history.itemRecord(for: "kill-hint")?.totalCount, 1, "kill-hint keeps ranking stats")
            assertTrue(history.entries().isEmpty, "kill-hint stores no replayable entry")
        }

        let key = "lightspot_search_history"
        assertTrue(waitUntil {
            UserDefaults.standard.data(forKey: key).map { String(decoding: $0, as: UTF8.self).contains("kill-hint") } ?? false
        }, "History was persisted")
        let stored = UserDefaults.standard.data(forKey: key).map { String(decoding: $0, as: UTF8.self) } ?? ""
        assertTrue(!stored.contains("killProcess"), "Persisted history holds no kill action")
        assertTrue(!stored.contains("kill-pid-") && !stored.contains("kill-port-"), "Persisted history holds no PID-keyed ids")

        // Kill entries written by an earlier version (or restored from its backup) are scrubbed.
        let legacyKill = SearchHistoryEntry(
            itemId: "kill-pid-4242", query: "kill 4242", title: "Terminate node (PID: 4242)",
            subtitle: "Press ↵ to terminate gracefully · ⌥↵ to force kill", category: .quickActions,
            iconType: .systemSymbol(name: "gearshape.2.fill"),
            action: .killProcess(pid: 4242, name: "node", force: false)
        )
        let legacyPortKill = SearchHistoryEntry(
            itemId: "kill-port-3000-4242", query: "kill :3000", title: "Kill node on Port :3000",
            subtitle: "PID: 4242", category: .quickActions,
            iconType: .systemSymbol(name: "network.badge.shield.half.filled"),
            action: .killProcess(pid: 4242, name: "node", force: true)
        )
        let legacyApp = SearchHistoryEntry(
            itemId: "app-com.apple.Terminal", query: "term", title: "Terminal", subtitle: "Application",
            category: .applications, iconType: .systemSymbol(name: "terminal"), action: .launchApp(path: "/System/Applications/Utilities/Terminal.app")
        )
        let usage = ItemUsageRecord(totalCount: 1, lastSelected: Date())
        history.restore(
            entries: [legacyKill, legacyPortKill, legacyApp],
            stats: [
                "kill-pid-4242": usage, "kill-app-4242": usage, "kill-cli-4242": usage,
                "kill-port-3000-4242": usage, "kill-hint": usage, "app-com.apple.Terminal": usage,
            ]
        )
        assertEqual(history.entries().map(\.itemId), ["app-com.apple.Terminal"], "Legacy kill entries are dropped")
        for id in ["kill-pid-4242", "kill-app-4242", "kill-cli-4242", "kill-port-3000-4242"] {
            assertTrue(history.itemRecord(for: id) == nil, "Legacy \(id) stats are dropped")
        }
        assertTrue(history.itemRecord(for: "kill-hint") != nil, "kill-hint ranking stats are kept")
        assertTrue(history.itemRecord(for: "app-com.apple.Terminal") != nil, "App ranking stats are kept")

        victim.terminate()
        history.reset()
        print("✅ Process kill history passed all tests!\n")
    }

    // MARK: - Test 14: Custom Commands Store & Engine Integration

    static func testCustomCommandsStore() {
        print("Testing CustomCommandsStore...")

        let store = CustomCommandsStore.shared
        let existing = store.entries()

        // 1. Reset to empty and test defaults / initial seeding
        store.reset(to: [])
        assertEqual(store.count(), 0, "Store reset to empty")

        // 2. Add commands of different types
        let urlCmd = CustomCommand(
            name: "Hacker News",
            type: .url,
            target: "news.ycombinator.com",
            keywords: ["hn", "tech", "news"]
        )
        let termCmd = CustomCommand(
            name: "Disk Usage",
            type: .terminal,
            target: "df -h",
            keywords: ["disk", "space", "storage"]
        )
        let appleCmd = CustomCommand(
            name: "Mute System",
            type: .appleScript,
            target: "set volume with output muted",
            keywords: ["sound", "silence"]
        )
        let shellCmd = CustomCommand(
            name: "Touch Scratch",
            type: .shell,
            target: "touch /tmp/scratch.txt",
            keywords: ["scratch", "file"]
        )

        store.add(urlCmd)
        store.add(termCmd)
        store.add(appleCmd)
        store.add(shellCmd)

        assertEqual(store.count(), 4, "Store has 4 commands")
        // Newly added items are at the front
        assertEqual(store.entries().first?.id, shellCmd.id, "Latest added command is at index 0")

        // 3. URL normalization
        assertEqual(urlCmd.normalizedURL?.absoluteString, "https://news.ycombinator.com", "Bare hostname gets https:// prepended")
        let fullURL = CustomCommand(name: "Full", type: .url, target: "http://localhost:8080/app")
        assertEqual(fullURL.normalizedURL?.absoluteString, "http://localhost:8080/app", "Explicit scheme preserved")

        // 4. Action mapping
        if case .openURL(let url) = urlCmd.searchAction {
            assertEqual(url.absoluteString, "https://news.ycombinator.com", "URL action maps correctly")
        } else {
            assertTrue(false, "urlCmd should produce .openURL action")
        }

        if case .runInTerminal(let command) = termCmd.searchAction {
            assertEqual(command, "df -h", "Terminal action maps correctly")
        } else {
            assertTrue(false, "termCmd should produce .runInTerminal action")
        }

        if case .runQuickAction(let script, let usesOsascript) = appleCmd.searchAction {
            assertEqual(script, "set volume with output muted", "AppleScript action maps correctly")
            assertTrue(usesOsascript, "AppleScript uses osascript")
        } else {
            assertTrue(false, "appleCmd should produce .runQuickAction with usesOsascript: true")
        }

        if case .runQuickAction(let script, let usesOsascript) = shellCmd.searchAction {
            assertEqual(script, "touch /tmp/scratch.txt", "Shell action maps correctly")
            assertTrue(!usesOsascript, "Shell does not use osascript")
        } else {
            assertTrue(false, "shellCmd should produce .runQuickAction with usesOsascript: false")
        }

        // 5. Update
        var updatedTerm = termCmd
        updatedTerm.name = "Disk Free Space"
        store.update(updatedTerm)
        let foundUpdated = store.entries().first(where: { $0.id == termCmd.id })
        assertEqual(foundUpdated?.name, "Disk Free Space", "Command updated successfully")

        // 6. Move / Reorder
        store.move(from: 0, offset: 2)
        assertEqual(store.entries()[2].id, shellCmd.id, "Move reorders command")
        store.move(from: 2, offset: -10)
        assertEqual(store.entries()[0].id, shellCmd.id, "Move clamps to bounds")

        // 7. Search matching (Name, Keyword, Target)
        let searchName = store.search(SearchQuery("hacker"))
        assertTrue(!searchName.isEmpty, "Search by name finds command")
        assertEqual(searchName.first?.title, "Hacker News", "Top match is Hacker News")
        assertEqual(searchName.first?.category, .customCommands, "Category is .customCommands")

        let searchKeyword = store.search(SearchQuery("storage"))
        assertTrue(!searchKeyword.isEmpty, "Search by keyword finds command")
        assertEqual(searchKeyword.first?.title, "Disk Free Space", "Keyword search matches Disk Free Space")

        let searchTarget = store.search(SearchQuery("output muted"))
        assertTrue(!searchTarget.isEmpty, "Search by target content finds command")
        assertEqual(searchTarget.first?.title, "Mute System", "Target search matches Mute System")

        // Subsequence noise below 65 is dropped
        let searchNoise = store.search(SearchQuery("zzq"))
        assertTrue(searchNoise.isEmpty, "Unrelated query returns empty results")

        // 8. Prefix commands and argument interpolation
        let ghCmd = CustomCommand(
            name: "GitHub",
            type: .url,
            target: "https://github.com/search?q={query}&type=repositories",
            keywords: ["github", "git"],
            prefix: "gh",
            iconSource: .runner
        )
        store.add(ghCmd)

        // Test exact prefix match without argument
        let exactPrefixSearch = store.search(SearchQuery("gh"))
        assertTrue(!exactPrefixSearch.isEmpty, "Search by prefix 'gh' finds command")
        assertEqual(exactPrefixSearch.first?.score, 96.0, "Exact prefix match has 96.0 score")

        // Test prefix command with argument (e.g. "gh spotlight")
        let prefixWithArgSearch = store.search(SearchQuery("gh spotlight"))
        assertTrue(!prefixWithArgSearch.isEmpty, "Prefix command 'gh spotlight' matches")
        assertEqual(prefixWithArgSearch.first?.score, 98.0, "Prefix with arg has 98.0 score")
        assertEqual(prefixWithArgSearch.first?.title, "GitHub for 'spotlight'", "Dynamic title matches")
        assertTrue(prefixWithArgSearch.first?.subtitle.contains("https://github.com/search?q=spotlight") == true, "Subtitle has interpolated query")
        if case .openURL(let targetURL) = prefixWithArgSearch.first?.action {
            assertEqual(targetURL.absoluteString, "https://github.com/search?q=spotlight&type=repositories", "URL has query substituted")
        } else {
            assertTrue(false, "Prefix result should produce .openURL action")
        }

        // Test runner icon and custom base64 icon
        assertTrue(ghCmd.runnerAppName.contains("Browser") || ghCmd.runnerAppName.contains("Chrome") || ghCmd.runnerAppName.contains("Safari"), "Runner app name resolved")
        let testBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
        var customIconCmd = ghCmd
        customIconCmd.iconSource = .custom
        customIconCmd.iconBase64 = testBase64
        if case .customImage(let b64) = customIconCmd.resolvedIconType {
            assertEqual(b64, testBase64, "Custom base64 icon preserved")
            let decoded = CustomIconCache.shared.image(for: b64)
            assertTrue(decoded != nil, "CustomIconCache successfully decodes base64 image")
        } else {
            assertTrue(false, "resolvedIconType should be .customImage")
        }

        // 9. SearchEngine integration & Top Hit promotion
        let engineGrouped = SearchEngine.shared.searchImmediate(SearchQuery("Hacker News"))
        assertEqual(engineGrouped[.topHit]?.count, 1, "Custom command promoted to Top Hit for exact match")
        assertEqual(engineGrouped[.topHit]?.first?.title, "Hacker News", "Top Hit title matches custom command")

        // Top Hit promotion for prefix commands ("gh spotlight")
        let enginePrefixGrouped = SearchEngine.shared.searchImmediate(SearchQuery("gh spotlight"))
        assertEqual(enginePrefixGrouped[.topHit]?.count, 1, "Prefix command promoted to Top Hit")
        assertEqual(enginePrefixGrouped[.topHit]?.first?.title, "GitHub for 'spotlight'", "Top hit title matches prefix command")

        // 10. Delete
        store.delete(id: ghCmd.id)
        store.delete(id: urlCmd.id)
        assertEqual(store.count(), 3, "Delete removes command")
        assertTrue(store.entries().allSatisfy { $0.id != urlCmd.id }, "Deleted command no longer in store")

        // Restore pre-existing state
        store.reset(to: existing)
        assertEqual(store.count(), existing.count, "Pre-existing custom commands restored")

        print("✅ CustomCommandsStore passed all tests!\n")
    }

    // MARK: - Test 15: VS Code Projects Provider

    static func testVSCodeProjectsProvider() {
        print("Testing VSCodeProjectsProvider...")

        // 1. Test URI parsing & percent decoding
        assertEqual(
            VSCodeProjectsProvider.parseURIPath("file:///Users/test/priv/my-app"),
            "/Users/test/priv/my-app",
            "parseURIPath parses standard file:// URI"
        )
        assertEqual(
            VSCodeProjectsProvider.parseURIPath("file:///Users/test/priv/my%20app"),
            "/Users/test/priv/my app",
            "parseURIPath unquotes percent-encoded spaces"
        )
        assertEqual(
            VSCodeProjectsProvider.parseURIPath("/Users/test/priv/direct-path"),
            "/Users/test/priv/direct-path",
            "parseURIPath accepts raw absolute path"
        )

        // 2. Test Noise Exclusion Heuristics
        assertTrue(!VSCodeProjectsProvider.shouldIncludePath("/Users/test/priv/project/.git"), "Rejects .git directory")
        assertTrue(!VSCodeProjectsProvider.shouldIncludePath("/Users/test/priv/project/.claude/worktrees/feat1"), "Rejects Claude worktree")
        assertTrue(!VSCodeProjectsProvider.shouldIncludePath("/Users/test/Library/Application Support/Code/User/agent-sessions.code-workspace"), "Rejects internal Code workspace")
        assertTrue(!VSCodeProjectsProvider.shouldIncludePath(NSHomeDirectory()), "Rejects home directory itself")
        assertTrue(!VSCodeProjectsProvider.shouldIncludePath("/nonexistent_path_xyz_12345"), "Rejects non-existent path")

        // 3. Test Tilde Shortening
        let home = NSHomeDirectory()
        assertEqual(
            VSCodeProjectsProvider.tildeShortenedPath(for: "\(home)/priv/shopify-cpixel"),
            "~/priv",
            "Shortens home directory prefix to tilde parent"
        )
        assertEqual(
            VSCodeProjectsProvider.tildeShortenedPath(for: "\(home)/Desktop"),
            "~",
            "Top-level home child has ~ display path"
        )

        // 4. Test VSCodeProject model initialization & tokens
        let proj1 = VSCodeProject(
            name: "shopify-cpixel",
            path: "/Users/test/priv/shopify-cpixel",
            displayPath: "~/priv",
            recency: 200.0
        )
        let proj2 = VSCodeProject(
            name: "mac-lightspot",
            path: "/Users/test/priv/mac-lightspot",
            displayPath: "~/priv",
            recency: 100.0
        )
        let proj3 = VSCodeProject(
            name: "cdm",
            path: "/Users/test/priv/cleandevmac/cdm",
            displayPath: "~/priv/cleandevmac",
            recency: 50.0
        )

        assertEqual(proj1.nameTokens, ["shopify", "cpixel"], "Hyphenated name split into tokens")
        assertEqual(proj1.initials, "sc", "Initials computed from tokens")
        assertEqual(proj2.initials, "ml", "Initials for mac-lightspot are ml")
        assertTrue(proj3.pathTokens.contains("cleandevmac"), "Path tokens extracted for cdm")

        let mockProjects = [proj1, proj2, proj3]

        // 5. Exact match
        let exactRes = VSCodeProjectsProvider.search(SearchQuery("shopify-cpixel"), projects: mockProjects)
        assertTrue(!exactRes.isEmpty, "Exact search finds project")
        assertEqual(exactRes.first?.title, "shopify-cpixel", "Top match is shopify-cpixel")
        assertEqual(exactRes.first?.category, .recentProjects, "Category is .recentProjects")
        if case .openFolder(let path) = exactRes.first?.action {
            assertEqual(path, "/Users/test/priv/shopify-cpixel", "Action is .openFolder with correct path")
        } else {
            print("❌ FAIL: Expected action .openFolder")
            exit(1)
        }

        // 6. Word-boundary match on hyphenated segment
        let wordRes = VSCodeProjectsProvider.search(SearchQuery("cpixel"), projects: mockProjects)
        assertTrue(!wordRes.isEmpty, "Hyphenated token 'cpixel' matches")
        assertEqual(wordRes.first?.title, "shopify-cpixel", "Top result is shopify-cpixel")

        let lightspotRes = VSCodeProjectsProvider.search(SearchQuery("lightspot"), projects: mockProjects)
        assertTrue(!lightspotRes.isEmpty, "Word boundary 'lightspot' matches mac-lightspot")
        assertEqual(lightspotRes.first?.title, "mac-lightspot", "Top result is mac-lightspot")

        // 7. Acronym initials match
        let scRes = VSCodeProjectsProvider.search(SearchQuery("sc"), projects: mockProjects)
        assertTrue(!scRes.isEmpty, "Initials 'sc' finds shopify-cpixel")
        assertEqual(scRes.first?.title, "shopify-cpixel", "Matches by initials sc")

        let mlRes = VSCodeProjectsProvider.search(SearchQuery("ml"), projects: mockProjects)
        assertTrue(!mlRes.isEmpty, "Initials 'ml' finds mac-lightspot")
        assertEqual(mlRes.first?.title, "mac-lightspot", "Matches by initials ml")

        // 8. Path segment matching
        let pathRes = VSCodeProjectsProvider.search(SearchQuery("cleandevmac"), projects: mockProjects)
        assertTrue(!pathRes.isEmpty, "Path token 'cleandevmac' finds cdm")
        assertEqual(pathRes.first?.title, "cdm", "Matches cdm via parent dir")

        // 9. Generic browse keywords
        let browseRes = VSCodeProjectsProvider.search(SearchQuery("proj"), projects: mockProjects)
        assertEqual(browseRes.count, 3, "Browse keyword 'proj' returns all projects")

        // 10. Subsequence / noise filter
        let noiseRes = VSCodeProjectsProvider.search(SearchQuery("zzq"), projects: mockProjects)
        assertTrue(noiseRes.isEmpty, "Unrelated query returns empty")

        print("✅ VSCodeProjectsProvider passed all tests!\n")
    }

    // MARK: - Test 16: Settings Backup (Export / Import)

    @MainActor
    static func testSettingsBackup() {
        print("Testing SettingsBackup...")

        // 1. Model creation & roundtrip JSON serialization
        let originalDate = Date(timeIntervalSince1970: 1700000000)
        let cmd1 = CustomCommand(
            name: "Hacker News",
            type: .url,
            target: "https://news.ycombinator.com",
            keywords: ["hn", "tech"]
        )
        let cmd2 = CustomCommand(
            name: "Docker Containers",
            type: .terminal,
            target: "docker ps",
            keywords: ["docker", "containers"]
        )

        let historyEntry = SearchHistoryEntry(
            itemId: "app-com.apple.Safari",
            query: "safari",
            title: "Safari",
            subtitle: "Application",
            category: .applications,
            iconType: .systemSymbol(name: "safari"),
            action: .launchApp(path: "/Applications/Safari.app"),
            selectedAt: originalDate,
            selectionCount: 3
        )
        let usageRecord = ItemUsageRecord(
            totalCount: 3,
            lastSelected: originalDate,
            keywords: ["safari": KeywordUsage(count: 3, lastSelected: originalDate)]
        )

        let originalBackup = LightspotSettingsBackup(
            version: 1,
            app: "com.lightspot.app",
            exportedAt: originalDate,
            preferences: LightspotPreferencesBackup(
                hotkeyOption: "commandSpace",
                autoStartEnabled: true,
                hideMenuBarIcon: false
            ),
            customCommands: [cmd1, cmd2],
            pinnedCommands: ["git status", "make build"],
            searchHistory: SearchHistoryBackupData(
                entries: [historyEntry],
                itemStats: ["app-com.apple.Safari": usageRecord]
            ),
            recentAppBundleIDs: ["com.apple.Safari", "com.apple.Terminal"]
        )

        // 2. Encode to JSON Data
        guard let encodedData = try? originalBackup.encode() else {
            print("❌ FAIL: Failed to encode LightspotSettingsBackup to JSON")
            exit(1)
        }
        assertTrue(encodedData.count > 50, "Encoded JSON has reasonable length")

        guard let jsonString = String(data: encodedData, encoding: .utf8) else {
            print("❌ FAIL: Encoded data is not valid UTF-8 string")
            exit(1)
        }
        assertTrue(jsonString.contains("\"version\" : 1"), "JSON contains version")
        assertTrue(jsonString.contains("\"app\" : \"com.lightspot.app\""), "JSON contains appIdentifier")
        assertTrue(jsonString.contains("\"Hacker News\""), "JSON contains custom commands")
        assertTrue(jsonString.contains("\"git status\""), "JSON contains pinned commands")
        assertTrue(jsonString.contains("\"commandSpace\""), "JSON contains hotkeyOption")

        // 3. Decode back and assert equality
        guard let decodedBackup = try? LightspotSettingsBackup.decode(from: encodedData) else {
            print("❌ FAIL: Failed to decode LightspotSettingsBackup from JSON")
            exit(1)
        }
        assertEqual(decodedBackup.version, 1, "Decoded version matches")
        assertEqual(decodedBackup.app, "com.lightspot.app", "Decoded app identifier matches")
        assertEqual(decodedBackup.preferences.hotkeyOption, "commandSpace", "Decoded hotkey matches")
        assertEqual(decodedBackup.preferences.autoStartEnabled, true, "Decoded autoStart matches")
        assertEqual(decodedBackup.preferences.hideMenuBarIcon, false, "Decoded hideMenuBarIcon matches")
        assertEqual(decodedBackup.customCommands.count, 2, "Decoded custom commands count matches")
        assertEqual(decodedBackup.customCommands[0].name, "Hacker News", "First custom command name matches")
        assertEqual(decodedBackup.pinnedCommands, ["git status", "make build"], "Decoded pinned commands match")
        assertEqual(decodedBackup.searchHistory?.entries.count, 1, "Decoded search history entries count matches")
        assertEqual(decodedBackup.recentAppBundleIDs, ["com.apple.Safari", "com.apple.Terminal"], "Decoded recent apps match")

        // 4. Schema version rejection
        let futureVersionJSON = jsonString.replacingOccurrences(of: "\"version\" : 1", with: "\"version\" : 999")
        let futureData = futureVersionJSON.data(using: .utf8)!
        do {
            _ = try LightspotSettingsBackup.decode(from: futureData)
            print("❌ FAIL: Future version 999 should have been rejected")
            exit(1)
        } catch let error as SettingsBackupError {
            assertEqual(error, .unsupportedVersion(999), "Throws unsupportedVersion for schema 999")
        } catch {
            print("❌ FAIL: Unexpected error type: \(error)")
            exit(1)
        }

        // 5. Invalid app identifier rejection
        let alienAppJSON = jsonString.replacingOccurrences(of: "\"app\" : \"com.lightspot.app\"", with: "\"app\" : \"com.other.app\"")
        let alienData = alienAppJSON.data(using: .utf8)!
        do {
            _ = try LightspotSettingsBackup.decode(from: alienData)
            print("❌ FAIL: Alien app identifier should have been rejected")
            exit(1)
        } catch let error as SettingsBackupError {
            assertEqual(error, .invalidAppIdentifier("com.other.app"), "Throws invalidAppIdentifier for other apps")
        } catch {
            print("❌ FAIL: Unexpected error type: \(error)")
            exit(1)
        }

        // 6. Corrupted JSON rejection
        let corruptedData = "this is not json at all!".data(using: .utf8)!
        do {
            _ = try LightspotSettingsBackup.decode(from: corruptedData)
            print("❌ FAIL: Corrupted data should have thrown error")
            exit(1)
        } catch is SettingsBackupError {
            // Success
        } catch {
            print("❌ FAIL: Expected SettingsBackupError for corrupted data")
            exit(1)
        }

        // 7. PinnedCommandsStore reset(to:) verification
        let pinsStore = PinnedCommandsStore.shared
        let originalPins = pinsStore.commands()
        pinsStore.reset(to: ["echo test1", "echo test2", "echo test3"])
        assertEqual(pinsStore.commands(), ["echo test1", "echo test2", "echo test3"], "PinnedCommandsStore.reset replaces pins")
        pinsStore.reset(to: originalPins)
        assertEqual(pinsStore.commands(), originalPins, "PinnedCommandsStore restores original pins")

        // 9. PathSanitizer & Home directory export anonymization
        let userHome = NSHomeDirectory()
        let username = NSUserName()
        let rawPath = "\(userHome)/projects/my-app/run.sh"
        let sanitized = PathSanitizer.sanitizeForExport(rawPath)
        assertEqual(sanitized, "~/projects/my-app/run.sh", "PathSanitizer replaces home directory with ~")
        assertTrue(!sanitized.contains(username), "Sanitized string does not contain username")

        let expandedPath = PathSanitizer.expandForImport(sanitized)
        assertEqual(expandedPath, rawPath, "PathSanitizer restores ~ to home directory on import")

        let userVarStr = "Hello ${USER}"
        let expandedUserVar = PathSanitizer.expandForImport(userVarStr)
        assertEqual(expandedUserVar, "Hello \(username)", "PathSanitizer expands ${USER}")

        // Test export settings JSON does not leak username
        let userCmd = CustomCommand(
            name: "Local Script",
            type: .shell,
            target: "\(userHome)/bin/myscript.sh",
            keywords: ["local"]
        )
        let leakTestBackup = LightspotSettingsBackup(
            preferences: LightspotPreferencesBackup(hotkeyOption: "commandSpace", autoStartEnabled: false, hideMenuBarIcon: false),
            customCommands: [userCmd],
            pinnedCommands: ["cd \(userHome)/Desktop"],
            searchHistory: nil,
            recentAppBundleIDs: nil
        )
        let exportedJSONData = try! leakTestBackup.encode()
        let exportedJSONString = String(data: exportedJSONData, encoding: .utf8)!
        assertTrue(!exportedJSONString.contains("/Users/\(username)"), "Exported backup JSON does not contain /Users/<username>")
        assertTrue(exportedJSONString.contains("~/bin/myscript.sh"), "Exported backup contains sanitized ~ path")
        assertTrue(exportedJSONString.contains("cd ~/Desktop"), "Exported backup contains sanitized pinned command")

        print("✅ SettingsBackup passed all tests!\n")

        // Test 14: Conversion Engine (Relaxed units, bases, currency)
        print("Testing ConversionEngine...")
        let fResult = ConversionEngine.convert("72F")
        assertTrue(fResult != nil, "72F converts")
        assertEqual(fResult?.value, "22.2222°C", "72F converts to ~22.2°C")

        let cResult = ConversionEngine.convert("100C")
        assertTrue(cResult != nil, "100C converts")
        assertEqual(cResult?.value, "212°F", "100C converts to 212°F")

        let kmResult = ConversionEngine.convert("10km")
        assertTrue(kmResult != nil, "10km converts")
        assertTrue(kmResult?.value.contains("mi") == true, "10km converted to miles")

        let lbsResult = ConversionEngine.convert("150lbs")
        assertTrue(lbsResult != nil, "150lbs converts")
        assertTrue(lbsResult?.value.contains("kg") == true, "150lbs converted to kg")

        let gbResult = ConversionEngine.convert("16GB")
        assertTrue(gbResult != nil, "16GB converts")
        assertEqual(gbResult?.value, "16,384 MB", "16GB converts to 16,384 MB")

        let hexResult = ConversionEngine.convert("0xFF")
        assertTrue(hexResult != nil, "0xFF converts")
        assertEqual(hexResult?.value, "255", "0xFF converts to 255")

        let binResult = ConversionEngine.convert("42 in bin")
        assertTrue(binResult != nil, "42 in bin converts")
        assertEqual(binResult?.value, "0b101010", "42 in bin is 0b101010")

        // Regression: the bare 0x/0b literal branches ran first, tried to parse "ff in dec"
        // as hex, failed and returned nil, so the README's own examples converted to nothing.
        assertEqual(ConversionEngine.convert("0xFF in dec")?.value, "255", "0xFF in dec converts to 255")
        assertEqual(ConversionEngine.convert("0b1010 in dec")?.value, "10", "0b1010 in dec converts to 10")
        assertEqual(ConversionEngine.convert("0xFF in bin")?.value, "0b11111111", "0xFF in bin converts to binary")
        assertEqual(ConversionEngine.convert("0b1010 to hex")?.value, "0xA", "0b1010 to hex converts to hex")
        assertEqual(ConversionEngine.convert("0XFF IN DEC")?.value, "255", "Prefixed base conversion is case-insensitive")
        assertEqual(ConversionEngine.convert("0xFF in dec")?.subtitle, "0xFF in decimal = 255", "Subtitle keeps the input as typed")
        assertEqual(ConversionEngine.convert("0b1010")?.value, "10", "Bare 0b1010 still converts")
        assertTrue(ConversionEngine.convert("0xZZ in dec") == nil, "Invalid hex digits do not convert")
        assertTrue(ConversionEngine.convert("10km in mi")?.value.contains("mi") == true, "Unit 'in' conversions still reach the unit engine")

        let currResult = ConversionEngine.convert("100 USD in EUR")
        assertTrue(currResult != nil, "100 USD in EUR converts")
        assertEqual(currResult?.value, "92.00 EUR", "100 USD in EUR is 92.00 EUR")

        // Regression: formatCurrency used Int(_: Double), which traps past Int.max.
        // "100000000000000000000 USD" crashed the app straight from the search field.
        let hugeAmount = ConversionEngine.convert("100000000000000000000 USD")
        assertTrue(hugeAmount != nil, "Astronomically large currency amounts convert instead of trapping")

        // Regression: the " in "/" to " split took a range from `lower` and applied it to
        // `clean`. "İ".lowercased() is longer than "İ", so the index ran past the end.
        let unicodeSplit = ConversionEngine.convert(String(repeating: "\u{0130}", count: 20) + " in eur")
        assertTrue(unicodeSplit == nil, "Unicode that changes length when lowercased does not trap the currency split")

        // Regression: splitting on `clean` must preserve case so "R$" is still recognised.
        let brlResult = ConversionEngine.convert("R$100 in USD")
        assertTrue(brlResult?.subtitle.contains("BRL") == true, "R$ prefix survives the in/to split")

        // Whole amounts keep their thousands separators (decimalFormatter had grouping off).
        assertEqual(ConversionEngine.convert("1500 usd in eur")?.value, "1,380 EUR", "Whole currency amounts keep their thousands separators")

        // Regression: default targets were chosen by prefix tests that every long form
        // missed, so "10 kilograms" answered "10 kg" and "10 gigabytes" answered in KB.
        assertTrue(ConversionEngine.convert("10 kilometers")?.value.contains("mi") == true, "kilometers defaults to miles like km")
        assertTrue(ConversionEngine.convert("10 kilograms")?.value.contains("lbs") == true, "kilograms defaults to lbs like kg")
        assertTrue(ConversionEngine.convert("10 ounces")?.value.contains("g") == true, "ounces defaults to grams like oz")
        assertTrue(ConversionEngine.convert("10 milligrams")?.value.contains("g") == true, "milligrams defaults to grams like mg")
        assertEqual(ConversionEngine.convert("16 gigabytes")?.value, "16,384 MB", "gigabytes defaults to MB like gb")
        assertTrue(ConversionEngine.convert("2 terabytes")?.value.contains("GB") == true, "terabytes defaults to GB like tb")

        // Verify CalculatorEngine.evaluateExtended connects properly
        let ext = CalculatorEngine.evaluateExtended("72F")
        assertTrue(ext != nil, "CalculatorEngine.evaluateExtended handles 72F")
        assertEqual(ext?.value, "22.2222°C", "evaluateExtended returns 22.2222°C")
        print("✅ ConversionEngine passed all tests!\n")

        // Test 15: WebSearchProvider (Engines & Prefixes)
        print("Testing WebSearchProvider...")
        let webProvider = WebSearchProvider.shared
        webProvider.defaultEngine = .google
        let googleResults = webProvider.search(SearchQuery("swift programming"))
        assertEqual(googleResults.first?.title, "Search Google for 'swift programming'", "Default engine searches Google")

        webProvider.defaultEngine = .duckDuckGo
        let ddgResults = webProvider.search(SearchQuery("swift programming"))
        assertEqual(ddgResults.first?.title, "Search DuckDuckGo for 'swift programming'", "Switching engine searches DuckDuckGo")
        webProvider.defaultEngine = .google // Restore

        let ghPrefix = webProvider.search(SearchQuery("gh react"))
        assertTrue(!ghPrefix.isEmpty, "Prefix gh returns results")
        assertEqual(ghPrefix.first?.title, "Search GitHub for 'react'", "gh react searches GitHub")
        assertEqual(ghPrefix.first?.score, 95, "Prefix search receives top score 95")

        let ytPrefix = webProvider.search(SearchQuery("yt lofi"))
        assertEqual(ytPrefix.first?.title, "Search YouTube for 'lofi'", "yt lofi searches YouTube")

        // URL Auto-Detection Tests
        assertEqual(WebSearchProvider.detectURL("facebook.com")?.absoluteString, "https://facebook.com", "Detects facebook.com as https://facebook.com")
        assertEqual(WebSearchProvider.detectURL("https://facebook.com")?.absoluteString, "https://facebook.com", "Preserves https://facebook.com")
        assertEqual(WebSearchProvider.detectURL("http://localhost:3000")?.absoluteString, "http://localhost:3000", "Preserves http://localhost:3000")
        assertEqual(WebSearchProvider.detectURL("localhost:8080")?.absoluteString, "http://localhost:8080", "Detects localhost:8080 as http://localhost:8080")
        assertEqual(WebSearchProvider.detectURL("127.0.0.1:5000")?.absoluteString, "http://127.0.0.1:5000", "Detects 127.0.0.1:5000")
        assertEqual(WebSearchProvider.detectURL("192.168.1.1")?.absoluteString, "http://192.168.1.1", "Detects IPv4 192.168.1.1")
        assertEqual(WebSearchProvider.detectURL("github.com/torvalds/linux")?.absoluteString, "https://github.com/torvalds/linux", "Detects github path")
        assertEqual(WebSearchProvider.detectURL("my-app.dev")?.absoluteString, "https://my-app.dev", "Detects .dev modern TLD")
        assertEqual(WebSearchProvider.detectURL("test.io")?.absoluteString, "https://test.io", "Detects .io modern TLD")
        assertEqual(WebSearchProvider.detectURL("vietnamnet.vn")?.absoluteString, "https://vietnamnet.vn", "Detects ccTLD .vn")

        // Negative URL cases (should be nil)
        assertEqual(WebSearchProvider.detectURL("facebook login"), nil, "Query with spaces is not a URL")
        assertEqual(WebSearchProvider.detectURL("2+2"), nil, "Math query is not a URL")
        assertEqual(WebSearchProvider.detectURL("v1.2.3"), nil, "Version string is not a URL")
        assertEqual(WebSearchProvider.detectURL("file.txt"), nil, "File extension is not a URL")
        assertEqual(WebSearchProvider.detectURL("hello"), nil, "Single word is not a URL")

        // WebSearchProvider search with URL query
        let urlSearchResults = webProvider.search(SearchQuery("facebook.com"))
        assertTrue(!urlSearchResults.isEmpty, "URL query returns results")
        assertEqual(urlSearchResults.first?.id, "web-url-facebook.com", "Primary result is direct URL")
        assertEqual(urlSearchResults.first?.title, "Open facebook.com", "Primary title opens direct URL")
        assertEqual(urlSearchResults.first?.subtitle, "https://facebook.com", "Primary subtitle is full URL")
        assertEqual(urlSearchResults.first?.score, 95, "Direct URL receives top score 95")
        if case .openURL(let u) = urlSearchResults.first?.action {
            assertEqual(u.absoluteString, "https://facebook.com", "Action is openURL")
        } else {
            print("❌ FAIL: Expected .openURL action for direct URL search")
            exit(1)
        }
        assertTrue(urlSearchResults.count >= 2, "Fallback search is included below URL")
        assertEqual(urlSearchResults[1].id, "web-facebook.com", "Second result is fallback search")
        assertEqual(urlSearchResults[1].score, 25, "Fallback search receives low score 25")

        // SearchEngine Top Hit promotion for direct URLs
        let engineGrouped = SearchEngine.shared.searchImmediate(SearchQuery("facebook.com"))
        let topHits = engineGrouped[.topHit] ?? []
        assertTrue(!topHits.isEmpty, "facebook.com is promoted to Top Hit")
        assertEqual(topHits.first?.title, "Open facebook.com", "Top Hit title is direct URL")
        if case .openURL(let u) = topHits.first?.action {
            assertEqual(u.absoluteString, "https://facebook.com", "Top Hit action is openURL")
        } else {
            print("❌ FAIL: Expected .openURL action for Top Hit")
            exit(1)
        }

        print("✅ WebSearchProvider passed all tests!\n")

        // Test 16: DevToolsProvider
        print("Testing DevToolsProvider...")
        let devProvider = DevToolsProvider.shared

        let uuidResults = devProvider.search(SearchQuery("uuid"))
        assertTrue(!uuidResults.isEmpty, "uuid search returns result")
        assertEqual(uuidResults.first?.category, .devTools, "uuid is devTools category")
        assertTrue(uuidResults.first?.title.contains("-") == true, "uuid formatted with dashes")

        let b64Results = devProvider.search(SearchQuery("b64 hello"))
        assertTrue(!b64Results.isEmpty, "b64 search returns result")
        assertEqual(b64Results.first?.title, "aGVsbG8=", "Base64 encodes 'hello'")

        let b64dResults = devProvider.search(SearchQuery("b64d aGVsbG8="))
        assertTrue(!b64dResults.isEmpty, "b64d search returns result")
        assertEqual(b64dResults.first?.title, "hello", "Base64 decodes 'aGVsbG8='")

        let urlencResults = devProvider.search(SearchQuery("urlencode hello world"))
        assertEqual(urlencResults.first?.title, "hello%20world", "urlencode encodes spaces")

        let urldecResults = devProvider.search(SearchQuery("urldecode hello%20world"))
        assertEqual(urldecResults.first?.title, "hello world", "urldecode decodes %20")

        let epochResults = devProvider.search(SearchQuery("epoch"))
        assertTrue(!epochResults.isEmpty, "epoch returns current timestamp")

        let colorResults = devProvider.search(SearchQuery("#3B82F6"))
        assertTrue(!colorResults.isEmpty, "Hex color matches")
        assertTrue(colorResults.first?.title.contains("#3B82F6") == true, "Color title contains hex")

        let jsonResults = devProvider.search(SearchQuery("json {\"a\":1}"))
        assertTrue(!jsonResults.isEmpty, "json pretty-prints")
        assertTrue(jsonResults.first?.action != nil, "json action is copyToClipboard")

        // Regression: "b64 " was matched before "b64 decode ", so decode encoded the word "decode".
        assertEqual(devProvider.search(SearchQuery("b64 decode aGVsbG8=")).first?.title, "hello", "b64 decode decodes")
        assertEqual(devProvider.search(SearchQuery("base64 decode aGVsbG8=")).first?.title, "hello", "base64 decode decodes")
        assertTrue(devProvider.search(SearchQuery("b64 decode")).isEmpty, "Bare 'b64 decode' does not encode the word 'decode'")
        assertTrue(devProvider.search(SearchQuery("b64 decode !!!")).isEmpty, "Invalid Base64 after 'b64 decode' does not fall through to encode")
        assertEqual(devProvider.search(SearchQuery("base64 hi")).first?.title, "aGk=", "base64 <text> still encodes")

        // Regression: "hash sha256 <text>" hashed the literal string "sha256 <text>".
        let helloSHA256 = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        let helloMD5 = "5d41402abc4b2a76b9719d911017c592"
        let helloSHA1 = "aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d"
        let allHashes = devProvider.search(SearchQuery("hash hello"))
        assertEqual(allHashes.map(\.title), [helloSHA256, helloMD5, helloSHA1], "hash <text> returns SHA-256, MD5 and SHA-1")
        let sha256Only = devProvider.search(SearchQuery("hash sha256 hello"))
        assertEqual(sha256Only.map(\.title), [helloSHA256], "hash sha256 <text> returns only SHA-256 of <text>")
        assertEqual(copiedText(sha256Only.first), helloSHA256, "hash sha256 copies the digest")
        assertEqual(devProvider.search(SearchQuery("hash md5 hello")).map(\.title), [helloMD5], "hash md5 <text> returns only MD5")
        assertEqual(devProvider.search(SearchQuery("hash SHA1 hello")).map(\.title), [helloSHA1], "hash SHA1 <text> is case-insensitive")
        assertEqual(devProvider.search(SearchQuery("hash md5 hello world")).first?.subtitle, "MD5 · 'hello world'", "Algorithm subcommand keeps spaces in the text")
        assertTrue(devProvider.search(SearchQuery("hash sha256")).isEmpty, "hash sha256 with no text does not hash the algorithm name")

        // Regression: only the JWT payload was decoded; the README promises the header too.
        let jwtToken = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkpvaG4gRG9lIiwiaWF0IjoxNTE2MjM5MDIyfQ.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"
        let jwtResults = devProvider.search(SearchQuery("jwt \(jwtToken)"))
        assertEqual(jwtResults.map(\.title), ["Decoded JWT Payload", "Decoded JWT Header"], "jwt shows payload then header")
        assertTrue(copiedText(jwtResults.first)?.contains("\"name\" : \"John Doe\"") == true, "JWT payload row copies the pretty payload")
        assertTrue(copiedText(jwtResults.last)?.contains("\"alg\" : \"HS256\"") == true, "JWT header row copies the pretty header")
        assertTrue(jwtResults.allSatisfy { $0.id.hasPrefix("dev-jwt-") }, "Both JWT rows keep the prefix the preview pane keys on")
        assertTrue(jwtResults.first?.id != jwtResults.last?.id, "JWT payload and header rows have distinct ids")
        assertEqual(devProvider.search(SearchQuery(jwtToken)).count, 2, "A raw token also decodes both parts")
        let otherJWT = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiI0MiJ9.c2ln"
        assertTrue(devProvider.search(SearchQuery(otherJWT)).first?.id != jwtResults.first?.id,
                   "Tokens sharing a header get different ids")

        // Regression: the README promised HEX, RGB and HSL copying; only HEX was offered.
        let swatch = devProvider.search(SearchQuery("#3498db"))
        assertEqual(swatch.count, 3, "Colour returns HEX, RGB and HSL rows")
        assertEqual(swatch.first?.title, "#3498DB · rgb(52, 152, 219) · hsl(204, 70%, 53%)", "Colour title shows HEX, RGB and HSL")
        assertEqual(swatch.map { copiedText($0) ?? "" }, ["#3498DB", "rgb(52, 152, 219)", "hsl(204, 70%, 53%)"], "Each colour row copies its own format")
        assertTrue(swatch.allSatisfy { $0.id.hasPrefix("dev-color-#3498DB") }, "Every colour row id starts with the HEX the swatch reads")
        assertEqual(Set(swatch.map(\.id)).count, 3, "Colour rows have distinct ids")
        assertEqual(copiedText(devProvider.search(SearchQuery("rgb(52, 152, 219)")).last), "hsl(204, 70%, 53%)", "rgb() input also offers HSL")
        assertEqual(copiedText(devProvider.search(SearchQuery("#ff00ff")).last), "hsl(300, 100%, 50%)", "Magenta hue wraps to 300, not -60")
        assertEqual(copiedText(devProvider.search(SearchQuery("#fff")).last), "hsl(0, 0%, 100%)", "Achromatic colours have zero hue and saturation")
        assertEqual(copiedText(devProvider.search(SearchQuery("#3498DB80")).last), "hsla(204, 70%, 53%, 0.50)", "Alpha carries into hsla()")

        // Regression: README says epoch converts "vice-versa"; only epoch -> date existed.
        let zoned = devProvider.search(SearchQuery("epoch 2024-01-15T10:30:00Z"))
        assertEqual(zoned.first?.title, "1705314600", "ISO 8601 date with zone converts to epoch seconds")
        assertEqual(copiedText(zoned.first), "1705314600", "Date -> epoch copies the seconds")
        assertEqual(devProvider.search(SearchQuery("epoch 2024-01-15T17:30:00+07:00")).first?.title, "1705314600", "A numeric zone offset is honoured")
        var localParts = DateComponents()
        (localParts.year, localParts.month, localParts.day, localParts.hour, localParts.minute) = (2024, 1, 15, 10, 30)
        let localEpoch = Int64(Calendar.current.date(from: localParts)!.timeIntervalSince1970)
        assertEqual(devProvider.search(SearchQuery("epoch 2024-01-15 10:30")).first?.title, "\(localEpoch)", "Zone-less date-time is read in local time")
        assertEqual(devProvider.search(SearchQuery("epoch 2024-01-15T10:30")).first?.title, "\(localEpoch)", "A T separator works too")
        (localParts.hour, localParts.minute) = (0, 0)
        let midnightEpoch = Int64(Calendar.current.date(from: localParts)!.timeIntervalSince1970)
        assertEqual(devProvider.search(SearchQuery("epoch 2024-01-15")).first?.title, "\(midnightEpoch)", "Bare date is local midnight")
        assertTrue(devProvider.search(SearchQuery("epoch 2024-02-30")).isEmpty, "Impossible dates do not convert")
        assertTrue(devProvider.search(SearchQuery("epoch hello")).isEmpty, "Non-dates do not convert")
        assertTrue(devProvider.search(SearchQuery("epoch 1700000000")).first?.id == "dev-epoch-1700000000", "Epoch -> date still works")

        print("✅ DevToolsProvider passed all tests!\n")

        // Test 17: NetworkInfoProvider & Enhanced TerminalLauncher
        print("Testing NetworkInfoProvider & TerminalLauncher...")
        let localIP = NetworkInfoProvider.shared.localIPv4Address()
        // If connected to network, localIP is non-nil IPv4 string
        if let ip = localIP {
            assertTrue(ip.contains("."), "Local IP contains dots")
        }

        let installedTerminals = TerminalAppOption.installedOptions
        assertTrue(installedTerminals.contains(.terminal), "Apple Terminal is always available")

        let currentTerm = TerminalLauncher.currentTerminal
        assertTrue(TerminalAppOption.allCases.contains(currentTerm), "Current terminal is valid")

        let itermScript = TerminalLauncher.itermScript(for: "git status")
        assertTrue(itermScript.contains("tell application \"iTerm\""), "iTerm script compiles structure")

        // Test 18: Enhanced Quick Actions
        print("Testing Enhanced Quick Actions...")
        let qaProvider = QuickActionsProvider.shared
        let dnsResults = qaProvider.search(SearchQuery("dns"))
        assertTrue(!dnsResults.isEmpty, "DNS search finds Flush DNS Cache")
        assertEqual(dnsResults.first?.title, "Flush DNS Cache", "Top result for dns is Flush DNS Cache")

        let desktopResults = qaProvider.search(SearchQuery("desktop"))
        assertTrue(!desktopResults.isEmpty, "Desktop search finds Show Desktop")
        assertEqual(desktopResults.first?.title, "Show Desktop", "Top result for desktop is Show Desktop")

        let dlResults = qaProvider.search(SearchQuery("downloads"))
        assertTrue(!dlResults.isEmpty, "Downloads search finds Open Downloads")
        assertEqual(dlResults.first?.title, "Open Downloads", "Top result for downloads is Open Downloads")

        let finderWinResults = qaProvider.search(SearchQuery("new finder"))
        assertTrue(!finderWinResults.isEmpty, "New finder search finds New Finder Window")
        assertEqual(finderWinResults.first?.title, "New Finder Window", "Top result for new finder is New Finder Window")

        let ipResults = qaProvider.search(SearchQuery("ip address"))
        assertTrue(!ipResults.isEmpty, "IP search finds IP Address")
        assertEqual(ipResults.first?.title, "IP Address", "Top result for ip is IP Address")
        assertTrue(ipResults.first?.subtitle.contains("Local:") == true, "IP Address subtitle shows Local IP")

        let termFinderResults = qaProvider.search(SearchQuery("terminal here"))
        if TerminalLauncher.activeFinderFolderPath() != nil {
            assertTrue(!termFinderResults.isEmpty, "Terminal here search finds Terminal in Finder Folder when Finder is open")
            assertEqual(termFinderResults.first?.title, "Terminal in Finder Folder", "Top result is Terminal in Finder Folder")
        } else {
            assertTrue(termFinderResults.isEmpty, "Terminal in Finder Folder is hidden when no Finder window is open")
        }

        // Test Sudo Stripping & Privilege Detection
        assertEqual(QuickActionsProvider.stripSudo(from: "sudo dscacheutil -flushcache; sudo killall -HUP mDNSResponder"),
                    "dscacheutil -flushcache; killall -HUP mDNSResponder", "Strips leading and chained sudo")
        assertEqual(QuickActionsProvider.stripSudo(from: "sudo purge"), "purge", "Strips sudo from single command")
        assertEqual(QuickActionsProvider.stripSudo(from: "echo 1 && sudo echo 2"), "echo 1 && echo 2", "Strips chained && sudo")
        assertEqual(QuickActionsProvider.stripSudo(from: "echo 1 || sudo echo 2"), "echo 1 || echo 2", "Strips chained || sudo")
        assertEqual(QuickActionsProvider.stripSudo(from: "cat foo | sudo tee bar"), "cat foo | tee bar", "Strips piped | sudo")
        assertEqual(QuickActionsProvider.stripSudo(from: "sudo -u postgres psql"), "sudo -u postgres psql",
                    "Keeps sudo that carries its own options (stripping would promote -u to the command)")
        assertEqual(QuickActionsProvider.stripSudo(from: "echo \"install sudo now\""), "echo \"install sudo now\"",
                    "Leaves a mid-argument sudo word alone")
        assertEqual(QuickActionsProvider.normalizePrivilegedCommand("admin:sudo purge"), "purge",
                    "normalizePrivilegedCommand strips both the admin: marker and sudo")

        assertTrue(QuickActionsProvider.requiresAdministratorPrivileges(script: "sudo dscacheutil -flushcache"), "sudo prefix requires admin")
        assertTrue(QuickActionsProvider.requiresAdministratorPrivileges(script: "dscacheutil -flushcache; killall -HUP mDNSResponder"), "mDNSResponder requires admin")
        assertTrue(QuickActionsProvider.requiresAdministratorPrivileges(script: "purge"), "purge requires admin")
        assertTrue(QuickActionsProvider.requiresAdministratorPrivileges(script: "sudo purge"), "sudo purge requires admin")
        assertTrue(QuickActionsProvider.requiresAdministratorPrivileges(script: "admin:whoami"), "admin: prefix requires admin")
        assertTrue(!QuickActionsProvider.requiresAdministratorPrivileges(script: "echo hello"), "echo hello does not require admin")
        assertTrue(!QuickActionsProvider.requiresAdministratorPrivileges(script: "pmset sleepnow"), "pmset sleepnow does not require admin")
        assertTrue(!QuickActionsProvider.requiresAdministratorPrivileges(script: "grep mDNSResponder /var/log/system.log"),
                   "Merely mentioning mDNSResponder does not require admin")
        assertTrue(QuickActionsProvider.requiresAdministratorPrivileges(script: "internal:toggle-touchid-sudo"),
                   "Actions flagged requiresAdmin in the action table are detected by script")

        // Every requiresAdmin action must actually route through the privileged path.
        for action in QuickActionsProvider.defaultActions where action.requiresAdmin {
            assertTrue(QuickActionsProvider.requiresAdministratorPrivileges(script: action.script),
                       "Admin action '\(action.name)' is detected as privileged")
        }

        let purgeResults = qaProvider.search(SearchQuery("purge"))
        assertTrue(!purgeResults.isEmpty, "Purge search finds Purge Inactive Memory")
        assertEqual(purgeResults.first?.title, "Purge Inactive Memory", "Top result for purge is Purge Inactive Memory")

        let touchIdResults = qaProvider.search(SearchQuery("touch id sudo"))
        assertTrue(!touchIdResults.isEmpty, "Touch ID sudo search finds Toggle Touch ID for Sudo")
        assertEqual(touchIdResults.first?.title, "Toggle Touch ID for Sudo", "Top result for touch id sudo is Toggle Touch ID for Sudo")

        print("✅ Enhanced Quick Actions passed all tests!\n")

        // Test 19: Universal Recent Projects Provider (Multi-IDE)
        print("Testing RecentProjectsProvider...")
        let discovered = RecentProjectsProvider.discoverAllProjects()
        assertTrue(!discovered.isEmpty, "Discovered >= 1 recent project across installed IDEs")
        if let first = discovered.first {
            assertTrue(!first.name.isEmpty, "First project has valid name")
            assertTrue(!first.displayPath.isEmpty, "First project has valid display path")
            assertTrue(!first.ideName.isEmpty, "First project has IDE tag")
        }

        // JetBrains config folders map to products by their name prefix.
        let jetBrainsCases: [(folder: String, name: String, firstID: String)] = [
            ("IntelliJIdea2025.2", "IntelliJ IDEA", "com.jetbrains.intellij"),
            ("IdeaIC2024.3", "IntelliJ IDEA CE", "com.jetbrains.intellij.ce"),
            ("PyCharm2025.1", "PyCharm", "com.jetbrains.pycharm"),
            ("PyCharmCE2024.3", "PyCharm CE", "com.jetbrains.pycharm.ce"),
            ("WebStorm2024.1", "WebStorm", "com.jetbrains.WebStorm"),
            ("GoLand2024.1", "GoLand", "com.jetbrains.goland"),
            ("CLion2024.1", "CLion", "com.jetbrains.CLion"),
            ("RustRover2024.2", "RustRover", "com.jetbrains.rustrover"),
            ("Rider2024.3", "Rider", "com.jetbrains.rider"),
            ("PhpStorm2025.1", "PhpStorm", "com.jetbrains.PhpStorm"),
            ("DataGrip2024.3", "DataGrip", "com.jetbrains.datagrip"),
            ("RubyMine2024.3", "RubyMine", "com.jetbrains.rubymine"),
            ("DataSpell2024.1", "DataSpell", "com.jetbrains.dataspell"),
            ("AndroidStudio2026.2.1", "Android Studio", "com.google.android.studio"),
            ("AndroidStudioPreview2026.3", "Android Studio Preview", "com.google.android.studio-EAP"),
        ]
        for testCase in jetBrainsCases {
            let product = RecentProjectsProvider.jetBrainsProduct(forFolder: testCase.folder)
            assertEqual(product?.name, testCase.name, "\(testCase.folder) is \(testCase.name)")
            assertEqual(product?.bundleIDs.first, testCase.firstID, "\(testCase.folder) prefers \(testCase.firstID)")
        }
        for folder in ["Toolbox", "consentOptions", "Chrome", "2024.1"] {
            assertEqual(RecentProjectsProvider.jetBrainsProduct(forFolder: folder), nil, "\(folder) is not an IDE config folder")
        }

        let ideaIDs = ["com.jetbrains.intellij", "com.jetbrains.intellij.ce"]
        assertEqual(RecentProjectsProvider.resolveInstalledBundleID(ideaIDs, isInstalled: { $0 == "com.jetbrains.intellij.ce" }),
                    "com.jetbrains.intellij.ce", "Falls through to the Community edition when only it is installed")
        assertEqual(RecentProjectsProvider.resolveInstalledBundleID(ideaIDs, isInstalled: { _ in true }),
                    "com.jetbrains.intellij", "Prefers the first candidate when several are installed")
        assertEqual(RecentProjectsProvider.resolveInstalledBundleID(["com.jetbrains.CLion"], isInstalled: { $0 == "com.jetbrains.CLion-EAP" }),
                    "com.jetbrains.CLion-EAP", "Finds an EAP build")
        assertEqual(RecentProjectsProvider.resolveInstalledBundleID(["com.jetbrains.CLion"], isInstalled: { _ in true }),
                    "com.jetbrains.CLion", "Prefers the stable build over EAP")
        assertEqual(RecentProjectsProvider.resolveInstalledBundleID(["com.jetbrains.rider"], isInstalled: { _ in false }), nil,
                    "No bundle ID when the IDE is not installed")

        // Zed: one database per channel under db/, read with its WAL, newest first.
        let zedHome = FileManager.default.temporaryDirectory.appendingPathComponent("lightspot-zed-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: zedHome) }
        let zedRoot = "\(zedHome)/Library/Application Support/Zed/db"
        for folder in ["0-global", "0-stable"] {
            try? FileManager.default.createDirectory(atPath: "\(zedRoot)/\(folder)", withIntermediateDirectories: true)
        }
        FileManager.default.createFile(atPath: "\(zedRoot)/0-global/db.sqlite", contents: Data())
        for name in ["old", "new", "multi-a", "multi-b", "remote"] {
            try? FileManager.default.createDirectory(atPath: "\(zedHome)/\(name)", withIntermediateDirectories: true)
        }

        // Zed keeps its connection open, so a fresh workspace sits in the WAL until a checkpoint.
        var zedConn: OpaquePointer?
        assertTrue(sqlite3_open("\(zedRoot)/0-stable/db.sqlite", &zedConn) == SQLITE_OK, "Opens the Zed fixture")
        let zedSQL = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE workspaces (workspace_id INTEGER PRIMARY KEY, paths TEXT, paths_order TEXT,
            remote_connection_id INTEGER, timestamp TEXT DEFAULT CURRENT_TIMESTAMP NOT NULL) STRICT;
        INSERT INTO workspaces (paths, timestamp) VALUES ('\(zedHome)/old', '2026-01-01 00:00:00');
        INSERT INTO workspaces (paths, timestamp) VALUES ('', '2026-03-01 00:00:00');
        INSERT INTO workspaces (paths, remote_connection_id, timestamp) VALUES ('\(zedHome)/remote', 1, '2026-04-01 00:00:00');
        INSERT INTO workspaces (paths, timestamp) VALUES ('\(zedHome)/multi-a' || char(10) || '\(zedHome)/multi-b', '2026-02-01 00:00:00');
        INSERT INTO workspaces (paths, timestamp) VALUES ('\(zedHome)/gone', '2026-02-15 00:00:00');
        PRAGMA wal_checkpoint(TRUNCATE);
        PRAGMA wal_autocheckpoint=0;
        INSERT INTO workspaces (paths, timestamp) VALUES ('\(zedHome)/new', '2026-05-01 00:00:00');
        """
        assertTrue(sqlite3_exec(zedConn, zedSQL, nil, nil, nil) == SQLITE_OK, "Builds the Zed fixture")
        let zedDBs = RecentProjectsProvider.zedDatabases(home: zedHome)
        assertEqual(zedDBs.map(\.path), ["\(zedRoot)/0-stable/db.sqlite"], "Finds Zed's stable database under db/, not 0-global")
        assertEqual(zedDBs.first?.bundleID, "dev.zed.Zed", "Stable channel opens with dev.zed.Zed")
        let zedProjects = RecentProjectsProvider.loadZedProjects(dbPath: "\(zedRoot)/0-stable/db.sqlite", iconAppPath: nil)
        sqlite3_close(zedConn)
        assertEqual(zedProjects.map(\.name), ["new", "multi-a", "multi-b", "old"],
                    "Zed: the WAL-only workspace first, every folder of a multi-folder one, no remote, empty or missing paths")
        assertTrue(zedProjects.map(\.recency) == zedProjects.map(\.recency).sorted(by: >), "Zed recency follows the timestamp")
        assertEqual(zedProjects.first?.ideBundleID, "dev.zed.Zed", "Zed projects open in Zed")
        assertEqual(zedProjects.first?.lastUsed, 1_777_593_600, "Zed: last used is the workspace's UTC timestamp")
        assertEqual(zedProjects.first(where: { $0.name == "multi-b" })?.lastUsed, 1_769_904_000, "Zed: every folder of a workspace shares its timestamp")

        // VS Code and Cursor: the recent list in state.vscdb, then the Open Recent menu,
        // then workspaceStorage by last write, then profileAssociations (a dictionary).
        let codeUser = "\(zedHome)/Code/User"
        for dir in ["globalStorage", "workspaceStorage/e1", "workspaceStorage/a1", "workspaceStorage/a2"] {
            try? FileManager.default.createDirectory(atPath: "\(codeUser)/\(dir)", withIntermediateDirectories: true)
        }
        for name in ["list-1", "list-2", "menu", "storage-new", "storage-old", "assoc"] {
            try? FileManager.default.createDirectory(atPath: "\(zedHome)/\(name)", withIntermediateDirectories: true)
        }
        let codeList = #"{"entries":[{"folderUri":"file://\#(zedHome)/list-1"},{"fileUri":"file://\#(zedHome)/assoc/a.txt"},"#
            + #"{"folderUri":"vscode-remote://ssh-remote+box/srv","remoteAuthority":"ssh-remote+box"},"#
            + #"{"workspace":{"id":"x","configPath":"file://\#(zedHome)/w.code-workspace"}},{"folderUri":"file://\#(zedHome)/list-2"}]}"#
        var codeConn: OpaquePointer?
        assertTrue(sqlite3_open("\(codeUser)/globalStorage/state.vscdb", &codeConn) == SQLITE_OK, "Opens the VS Code fixture")
        let codeSQL = """
        CREATE TABLE ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB);
        INSERT INTO ItemTable VALUES ('history.recentlyOpenedPathsList', '\(codeList)');
        """
        assertTrue(sqlite3_exec(codeConn, codeSQL, nil, nil, nil) == SQLITE_OK, "Builds the VS Code fixture")
        sqlite3_close(codeConn)
        let codeStorage: [String: Any] = [
            "lastKnownMenubarData": ["menus": ["File": ["items": [
                ["id": "submenuitem.MenubarRecentMenu", "submenu": ["items": [
                    ["id": "openRecentFolder", "uri": ["scheme": "file", "path": "\(zedHome)/menu"]],
                    ["id": "openRecentFolder", "uri": ["scheme": "vscode-remote", "path": "/srv"]],
                    ["id": "openRecentFile", "uri": ["scheme": "file", "path": "\(zedHome)/assoc"]],
                    ["id": "openRecentFolder", "uri": ["scheme": "file", "path": "\(zedHome)/list-1"]],
                ]]],
            ]]]],
            "profileAssociations": ["workspaces": ["file://\(zedHome)/assoc": "__default__profile__", "file://\(zedHome)/storage-old": "__default__profile__"]],
        ]
        try? JSONSerialization.data(withJSONObject: codeStorage).write(to: URL(fileURLWithPath: "\(codeUser)/globalStorage/storage.json"))
        let storageFolders: [(dir: String, folder: String, age: TimeInterval)] = [
            ("e1", "storage-new", 3_600), ("a1", "storage-old", 86_400), ("a2", "storage-old", 7 * 86_400),
        ]
        for entry in storageFolders {
            let dir = "\(codeUser)/workspaceStorage/\(entry.dir)"
            FileManager.default.createFile(atPath: "\(dir)/workspace.json", contents: Data(#"{"folder":"file://\#(zedHome)/\#(entry.folder)"}"#.utf8))
            FileManager.default.createFile(atPath: "\(dir)/state.vscdb", contents: Data())
            try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -entry.age)], ofItemAtPath: "\(dir)/state.vscdb")
        }
        let codeProjects = RecentProjectsProvider.loadVSCodeFamilyProjects(userDir: codeUser, ideName: "VS Code", ideBundleID: "com.microsoft.VSCode", iconAppPath: nil)
        assertEqual(codeProjects.map(\.name), ["list-1", "list-2", "menu", "storage-new", "storage-old", "assoc"],
                    "VS Code: recent list, menu, workspaceStorage newest first, then profileAssociations; no remote, file or workspace entries")
        let storageOld = codeProjects.first(where: { $0.name == "storage-old" })?.lastUsed ?? 0
        assertTrue(abs(storageOld - Date(timeIntervalSinceNow: -86_400).timeIntervalSince1970) < 60,
                   "VS Code: last used is the newest of a folder's workspaceStorage writes")
        assertEqual(codeProjects.first(where: { $0.name == "list-1" })?.lastUsed, nil, "VS Code: no date without workspaceStorage")

        // JetBrains: the IDE moves an opened project to the end of additionalInfo and lists
        // it reversed, without hidden entries.
        let jetBrainsXML = """
        <application>
          <component name="RecentProjectsManager">
            <option name="additionalInfo">
              <map>
                <entry key="$USER_HOME$/old">
                  <value>
                    <RecentProjectMetaInfo frameTitle="old">
                      <option name="activationTimestamp" value="1700000000000" />
                      <option name="colorInfo"><map><entry key="$USER_HOME$/not-a-project" /></map></option>
                    </RecentProjectMetaInfo>
                  </value>
                </entry>
                <entry key="$USER_HOME$/hidden">
                  <value><RecentProjectMetaInfo><option name="hidden" value="true" /></RecentProjectMetaInfo></value>
                </entry>
                <entry key="$USER_HOME$/R&amp;D">
                  <value>
                    <RecentProjectMetaInfo>
                      <option name="activationTimestamp" value="1700000500000" />
                      <option name="projectOpenTimestamp" value="1700000900000" />
                    </RecentProjectMetaInfo>
                  </value>
                </entry>
              </map>
            </option>
            <option name="lastOpenedProject" value="$USER_HOME$/R&amp;D" />
          </component>
        </application>
        """
        let jetBrains = RecentProjectsProvider.parseJetBrainsRecentProjects(Data(jetBrainsXML.utf8), home: "/Users/test")
        assertEqual(jetBrains.map(\.path), ["/Users/test/R&D", "/Users/test/old"],
                    "JetBrains: newest last in the file, hidden and nested entries skipped, XML entities decoded")
        assertEqual(jetBrains.map(\.lastUsed), [1_700_000_900, 1_700_000_000], "JetBrains: last used is the later timestamp, in seconds")

        // Sublime Text: recent_workspaces name .sublime-workspace files; folder_history folders.
        let sublimeSession = #"{"folder_history":["/p/folder"],"workspaces":{"recent_workspaces":["/p/proj/proj.sublime-workspace","/p/other"]}}"#
        assertEqual(RecentProjectsProvider.parseSublimeSession(Data(sublimeSession.utf8)), ["/p/proj", "/p/other", "/p/folder"],
                    "Sublime: a workspace file's folder, then folder history")
        let sublimeLocal = "\(zedHome)/Library/Application Support/Sublime Text/Local"
        try? FileManager.default.createDirectory(atPath: sublimeLocal, withIntermediateDirectories: true)
        for (file, age) in [("Session.sublime_session", 86_400.0), ("Auto Save Session.sublime_session", 60.0)] {
            FileManager.default.createFile(atPath: "\(sublimeLocal)/\(file)", contents: Data("{}".utf8))
            try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: "\(sublimeLocal)/\(file)")
        }
        assertEqual(RecentProjectsProvider.sublimeSessionFiles(home: zedHome, folder: "Sublime Text").map { URL(fileURLWithPath: $0).lastPathComponent },
                    ["Auto Save Session.sublime_session", "Session.sublime_session"], "Sublime: the session written last is read first")

        // The row's ↵ hint names the editor ↵ opens the project in, when it is installed.
        let hintProjects = [
            RecentProject(name: "zed-proj", path: "/z/zed-proj", displayPath: "/z/zed-proj", ideName: "Zed",
                          ideBundleID: "dev.zed.Zed", iconAppPath: "/Applications/Zed.app", recency: 1),
            RecentProject(name: "gone-proj", path: "/z/gone-proj", displayPath: "/z/gone-proj", ideName: "PyCharm",
                          ideBundleID: nil, iconAppPath: nil, recency: 0.5),
        ]
        let hinted = RecentProjectsProvider.search(SearchQuery("proj"), in: hintProjects)
        assertEqual(hinted.first(where: { $0.title == "zed-proj" })?.opensWith, "Zed", "A Zed project's ↵ hint says Zed")
        assertEqual(hinted.first(where: { $0.title == "gone-proj" })?.opensWith, nil, "No editor named when it is not installed")
        assertEqual(hinted.first?.withScore(1).opensWith, "Zed", "A rescored copy keeps the editor")

        // A folder open in several editors belongs to the one that had it last, by date.
        func project(_ ide: String, recency: Double, lastUsed: TimeInterval?) -> RecentProject {
            RecentProject(name: "p", path: "/p", displayPath: "/p", ideName: ide, ideBundleID: nil, iconAppPath: nil, recency: recency, lastUsed: lastUsed)
        }
        assertTrue(RecentProjectsProvider.isMoreRecent(project("Zed", recency: 0.5, lastUsed: 200), than: project("VS Code", recency: 0.9, lastUsed: 100)),
                   "The later date wins over a higher place in a longer list")
        assertTrue(RecentProjectsProvider.isMoreRecent(project("Sublime Text", recency: 0.9, lastUsed: nil), than: project("VS Code", recency: 0.5, lastUsed: 100)),
                   "Without two dates, the place in each list decides")

        // Test 20: Process Killer Provider
        print("Testing ProcessKillerProvider...")
        let killer = ProcessKillerProvider.shared

        let hintResults = killer.search(SearchQuery("kill "))
        assertTrue(!hintResults.isEmpty, "kill with trailing space returns hint")
        assertEqual(hintResults.first?.id, "kill-hint", "Returns kill-hint")

        let pidResults = killer.search(SearchQuery("kill 99999"))
        assertTrue(!pidResults.isEmpty, "kill with PID returns result")
        if case .killProcess(let pid, _, _) = pidResults.first?.action {
            assertEqual(pid, 99999, "Kills correct PID 99999")
        } else {
            print("❌ FAIL: Expected .killProcess action for kill 99999")
            exit(1)
        }

        let finderResults = killer.search(SearchQuery("kill Finder"))
        assertTrue(!finderResults.isEmpty, "kill Finder finds running Finder process")
        assertTrue(finderResults.first?.title.contains("Finder") == true, "Title mentions Finder")
        if case .killProcess(_, let name, _) = finderResults.first?.action {
            assertTrue(name.contains("Finder"), "Action target is Finder")
        } else {
            print("❌ FAIL: Expected .killProcess action for kill Finder")
            exit(1)
        }

        // Protected processes are never offered.
        let ownPID = ProcessInfo.processInfo.processIdentifier
        assertTrue(ProcessKillerProvider.isProtected(pid: 0, name: "kernel_task"), "kernel_task is protected")
        assertTrue(ProcessKillerProvider.isProtected(pid: 1, name: "launchd"), "launchd is protected")
        assertTrue(ProcessKillerProvider.isProtected(pid: ownPID, name: "test_engine"), "Lightspot's own PID is protected")
        assertTrue(ProcessKillerProvider.isProtected(pid: 54321, name: "WindowServer"), "WindowServer is protected by name")
        assertTrue(ProcessKillerProvider.isProtected(pid: 54321, name: "loginwindow"), "loginwindow is protected by name")
        assertTrue(ProcessKillerProvider.isProtected(pid: -1, name: "Process -1"), "kill(-1) would signal every process")
        assertTrue(!ProcessKillerProvider.isProtected(pid: 54321, name: "node"), "Ordinary processes are offered")

        func killedPIDs(_ query: String) -> [Int32] {
            killer.search(SearchQuery(query)).compactMap {
                if case .killProcess(let pid, _, _) = $0.action { return pid }
                return nil
            }
        }
        killer.scanCLIProcesses()
        assertTrue(!killedPIDs("kill launchd").contains(1), "kill launchd does not offer PID 1")
        assertTrue(!killedPIDs("kill 1").contains(1), "kill 1 does not offer PID 1")
        assertTrue(!killedPIDs("kill -1").contains(-1), "kill -1 does not offer PID -1")
        assertTrue(!killedPIDs("kill \(ownPID)").contains(ownPID), "Lightspot's own PID is not offered")
        assertTrue(!killer.search(SearchQuery("kill windowserver")).contains(where: { $0.title.contains("WindowServer") }),
                   "WindowServer is not offered")

        // Port lookups list listeners only, named by their command.
        assertTrue(ProcessKillerProvider.listeningPortsArguments.contains("-sTCP:LISTEN"), "lsof is restricted to listening sockets")
        let lsofSample = "p100\ncnode\nf5\nn*:3000\nf6\nn[::1]:3000\np200\ncpostgres\nf7\nn127.0.0.1:5432\nf8\nn127.0.0.1:50990->127.0.0.1:3000\n"
        assertEqual(ProcessKillerProvider.parseListeningPorts(lsofSample), [
            3000: [ProcessKillerProvider.PortListener(pid: 100, command: "node")],
            5432: [ProcessKillerProvider.PortListener(pid: 200, command: "postgres")],
        ], "Parses lsof -F output, de-duplicates IPv4/IPv6 and skips connected sockets")

        // Live: an nc server listens, a second nc connects as a client. Only the server
        // is offered, and under its command name rather than "Port :N Process".
        let probe = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var addressLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                bind(probe, generic, addressLength) == 0 && getsockname(probe, generic, &addressLength) == 0
            }
        }
        close(probe)
        assertTrue(bound, "Found a free port")
        let livePort = UInt16(bigEndian: address.sin_port)

        func netcat(_ arguments: [String]) -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
            process.arguments = arguments
            process.standardInput = Pipe()  // held open so nc keeps its socket
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            return process
        }
        let server = netcat(["-l", "127.0.0.1", String(livePort)])
        let client = netcat(["127.0.0.1", String(livePort)])
        do {
            try server.run()
            Thread.sleep(forTimeInterval: 0.4)
            try client.run()
            Thread.sleep(forTimeInterval: 0.4)
            let listeners = killer.scanListeningPorts()[livePort] ?? []
            assertEqual(listeners.map(\.pid), [server.processIdentifier], "Only the listening process is found on :\(livePort)")
            let liveResults = killer.search(SearchQuery("kill :\(livePort)"))
            let serverRow = liveResults.first(where: { $0.id == "kill-port-\(livePort)-\(server.processIdentifier)" })
            assertEqual(serverRow?.title, "Kill nc on Port :\(livePort)", "A CLI listener is titled by its command")
            assertTrue(!killedPIDs("kill :\(livePort)").contains(client.processIdentifier), "kill :port does not offer the client")
        } catch {
            print("⚠️  Skipped live port test: could not start nc: \(error)")
        }
        for process in [client, server] where process.isRunning { process.terminate() }

        print("✅ RecentProjectsProvider & ProcessKillerProvider passed all tests!\n")

        // Test 21: Default Browser Integration
        print("Testing BrowserIntegrationProvider...")
        if let defaultBrowser = BrowserIntegrationProvider.defaultBrowser() {
            assertTrue(!defaultBrowser.name.isEmpty, "Default browser has name")
            assertTrue(!defaultBrowser.bundleID.isEmpty, "Default browser has bundle ID")
        }
        let formattedURL1 = BrowserIntegrationProvider.formatDisplayURL("https://partners.shopify.com/12345/stores")
        assertEqual(formattedURL1, "partners.shopify.com/12345/stores", "Formats clean URL with full path")
        let formattedURL2 = BrowserIntegrationProvider.formatDisplayURL("https://apple.com/")
        assertEqual(formattedURL2, "apple.com", "Strips trailing slash for root URL")
        let formattedURL3 = BrowserIntegrationProvider.formatDisplayURL("https://github.com/pulls?q=is%3Apr")
        assertEqual(formattedURL3, "github.com/pulls?q=is%3Apr", "Preserves query parameters")

        // Browser History Option & ItemType Tests
        assertEqual(BrowserHistoryDays.threeDays.rawValue, 3, "3 days rawValue")
        assertEqual(BrowserHistoryDays.sevenDays.rawValue, 7, "7 days rawValue")
        assertEqual(BrowserHistoryDays.disabled.rawValue, 0, "0 days rawValue")

        let browserProvider = BrowserIntegrationProvider.shared
        let originalLimit = browserProvider.historyLimitDays
        browserProvider.historyLimitDays = .threeDays
        assertEqual(browserProvider.historyLimitDays, .threeDays, "Sets 3 days limit")
        browserProvider.historyLimitDays = .sevenDays
        assertEqual(browserProvider.historyLimitDays, .sevenDays, "Sets 7 days limit")
        browserProvider.historyLimitDays = originalLimit // Restore

        // BrowserItem with .history
        let testHistoryItem = BrowserItem(
            title: "Test History Page",
            urlString: "https://example.com/test",
            itemType: .history,
            browserName: "Google Chrome",
            browserAppPath: "/Applications/Google Chrome.app"
        )
        assertEqual(testHistoryItem.itemType, .history, "ItemType is history")
        assertEqual(testHistoryItem.displayURL, "example.com/test", "Formatted display URL")

        // Test 22: In-Memory Clipboard History
        print("Testing ClipboardHistoryManager...")
        let clipManager = ClipboardHistoryManager.shared
        clipManager.clearHistory()
        clipManager.addEntry(content: "Lightspot ephemeral clipboard test string")
        let entries = clipManager.allEntries()
        assertTrue(!entries.isEmpty, "Clipboard entry was added")
        assertEqual(entries.first?.content, "Lightspot ephemeral clipboard test string", "Content matches")

        let clipSearch = clipManager.search(SearchQuery("clip Lightspot"))
        assertTrue(!clipSearch.isEmpty, "clip search matches clipboard entry")
        clipManager.clearHistory()
        assertTrue(clipManager.allEntries().isEmpty, "clearHistory purges in-memory buffer")

        // Test 23: Quick Text Snippets & Variable Expansion
        print("Testing SnippetsStore...")
        let expanded = SnippetsStore.expandVariables(in: "Date: {{date}}, UUID: {{uuid}}")
        assertTrue(!expanded.contains("{{date}}"), "date placeholder replaced")
        assertTrue(!expanded.contains("{{uuid}}"), "uuid placeholder replaced")

        let snippetSearch = SnippetsStore.shared.search(SearchQuery("date"))
        assertTrue(!snippetSearch.isEmpty, "Snippet search finds Date snippet")

        // `displayOrder` drives the UI. A category missing from it would vanish from the
        // panel entirely, and duplicates would render a section twice.
        assertEqual(ResultCategory.displayOrder.count, ResultCategory.allCases.count,
                    "displayOrder covers every ResultCategory")
        assertEqual(Set(ResultCategory.displayOrder).count, ResultCategory.displayOrder.count,
                    "displayOrder has no duplicates")
        for category in ResultCategory.allCases {
            assertTrue(ResultCategory.displayOrder.contains(category),
                       "\(category.displayName) has a display position")
        }
        assertEqual(ResultCategory.displayOrder.first, .topHit, "Top Hit sorts first")
        assertEqual(ResultCategory.displayOrder.last, .webSearch, "Web Search is the trailing fallback")
        assertTrue(ResultCategory.displayOrder.firstIndex(of: .calculator)!
                   < ResultCategory.displayOrder.firstIndex(of: .applications)!,
                   "Calculator outranks Applications")
        assertTrue(ResultCategory.displayOrder.firstIndex(of: .devTools)!
                   < ResultCategory.displayOrder.firstIndex(of: .shellHistory)!,
                   "Developer Tools outrank Terminal History")

        // The engine renders in displayOrder, not in enum declaration order.
        let orderProbe: [ResultCategory: [SearchResult]] = [
            .webSearch: [SearchResult(id: "w", title: "w", subtitle: "", iconType: .systemSymbol(name: "globe"),
                                      category: .webSearch, score: 10, action: .copyToClipboard("w"))],
            .calculator: [SearchResult(id: "c", title: "c", subtitle: "", iconType: .systemSymbol(name: "equal"),
                                       category: .calculator, score: 90, action: .copyToClipboard("c"))],
            .applications: [SearchResult(id: "a", title: "a", subtitle: "", iconType: .systemSymbol(name: "app"),
                                         category: .applications, score: 95, action: .copyToClipboard("a"))]
        ]
        assertEqual(SearchEngine.orderedCategories(from: orderProbe), [.calculator, .applications, .webSearch],
                    "orderedCategories renders calculator above applications above web search")

        // Regression: FuzzyMatcher's substring tier used String.contains, a Foundation
        // collating search ~31x slower than a byte-wise scan. Verify the replacement
        // agrees with Foundation on the cases the matcher actually sees.
        for (hay, needle) in [("hello world", "lo w"), ("hello", "hello"), ("a", "abc"),
                              ("h\u{e9}llo", "\u{e9}ll"), ("abc", "abcd"), ("aaab", "aab"),
                              ("safari browser", "saf"), ("safari", "zzz")] {
            assertEqual(containsSubstring(hay, needle), hay.contains(needle),
                        "containsSubstring(\"\(hay)\", \"\(needle)\") matches Foundation")
        }
        assertEqual(FuzzyMatcher.score(query: SearchQuery("ari"), targetLower: "safari", targetTokens: ["safari"]), 65,
                    "Substring tier still scores 65")
        assertTrue(FuzzyMatcher.score(query: SearchQuery("zzq"), targetLower: "safari", targetTokens: ["safari"]) == nil,
                   "Non-matching query still scores nil")

        // Regression: `.urlQueryAllowed` leaves &, =, + and ? intact, so a query became
        // part of the URL's structure — "c++" reached the engine as "c  ".
        for (raw, mustNotContain) in [("c++", "q=c++"), ("a&b=c", "q=a&b=c"), ("1+1", "q=1+1")] {
            let webResults = WebSearchProvider.shared.search(SearchQuery(raw))
            guard case .openWebSearch(let url)? = webResults.last?.action else {
                assertTrue(false, "Web search produced a URL for '\(raw)'")
                continue
            }
            assertTrue(!url.absoluteString.contains(mustNotContain),
                       "'\(raw)' is percent-encoded as a query value, not left as URL structure")
            assertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?
                            .queryItems?.first(where: { $0.name == "q" })?.value,
                        raw, "'\(raw)' round-trips through the search URL intact")
        }

        // Custom URL commands share the same encoder.
        let encodedCmd = CustomCommand(name: "Issue", type: .url, target: "https://example.com/s?x=1", keywords: ["iss"])
        assertTrue(encodedCmd.interpolatedTarget(with: "a&b").hasSuffix("q=a%26b"),
                   "Custom URL command encodes & in the interpolated query")

        // Regression: DevTools ids were built from String.hashValue, which is seeded per
        // process, so every launch produced ids that could never match persisted history.
        let b64a = DevToolsProvider.shared.search(SearchQuery("b64 hello"))
        let b64b = DevToolsProvider.shared.search(SearchQuery("b64 hello"))
        assertEqual(b64a.first?.id, b64b.first?.id, "DevTools ids are deterministic for the same input")
        assertTrue(b64a.first?.id.hasPrefix("dev-b64-") == true, "DevTools id keeps its stable prefix")
        assertTrue(DevToolsProvider.shared.search(SearchQuery("b64 world")).first?.id != b64a.first?.id,
                   "DevTools ids still differ between inputs")

        // Regression: clipboard search lowercased every entry's full content per keystroke.
        clipManager.clearHistory()
        clipManager.addEntry(content: "MiXeD CaSe Lightspot Needle " + String(repeating: "x", count: 200_000))
        assertTrue(!clipManager.search(SearchQuery("clip needle")).isEmpty,
                   "Clipboard search matches case-insensitively via the pre-computed field")
        assertEqual(clipManager.allEntries().first?.firstLine.hasPrefix("MiXeD CaSe"), true,
                    "firstLine is derived from the head of a large entry")
        clipManager.clearHistory()

        // Test 24: System Info Provider (Mach/IOKit)
        print("Testing SystemInfoProvider...")
        let sysInfo = SystemInfoProvider.shared.collectSystemInfo()
        assertTrue(!sysInfo.ramTotalGB.isEmpty, "RAM total is reported")
        assertTrue(!sysInfo.uptime.isEmpty, "Uptime is reported")

        let sysResults = SystemInfoProvider.shared.search(SearchQuery("sys"))
        assertTrue(!sysResults.isEmpty, "sys search returns hardware HUD")
        assertEqual(sysResults.first?.id, "system-hud", "HUD result ID is system-hud")

        // Words that name the HUD outright beat an app that only starts with them.
        for word in ["memory", "mem", "cpu usage", "free memory", "disk space", "load average", "resources", "System Info"] {
            assertEqual(SystemInfoProvider.shared.search(SearchQuery(word)).first?.score, 98, "'\(word)' names the HUD")
        }
        // Words that also name Disk Utility, the Storage pane or PowerPoint list it below them.
        for word in ["disk", "storage", "power", "charging", "performance"] {
            assertEqual(SystemInfoProvider.shared.search(SearchQuery(word)).first?.score, 90, "'\(word)' lists the HUD")
        }
        // Three letters of a one-word keyword list it while typing; phrases need the whole word.
        for partial in ["hardw", "upti", "memo", "batt", "res", "spec"] {
            assertEqual(SystemInfoProvider.shared.search(SearchQuery(partial)).first?.score, 75, "'\(partial)' lists the HUD")
        }
        for unrelated in ["up", "me", "dis", "fre", "boo", "chrome", "systemd"] {
            assertTrue(SystemInfoProvider.shared.search(SearchQuery(unrelated)).isEmpty, "'\(unrelated)' does not list the HUD")
        }
        let diskEngine = SearchEngine.shared.searchImmediate(SearchQuery("storage"))
        assertEqual(diskEngine[.topHit]?.first?.title, "Storage", "The Storage pane keeps Top Hit for 'storage'")
        assertTrue(diskEngine[.quickActions]?.contains(where: { $0.id == "system-hud" }) == true, "The HUD is still listed for 'storage'")

        print("✅ Browser, Clipboard, Snippets, and System HUD passed all tests!\n")

        // Test 25: FirstRunManager
        print("Testing FirstRunManager...")
        @MainActor
        final class MockFirstRunDelegate: FirstRunDelegate {
            var rebuildMenuCallCount = 0
            var alertTitle: String?
            var alertMessage: String?

            func rebuildMenu() {
                rebuildMenuCallCount += 1
            }

            func showAlert(title: String, message: String) {
                alertTitle = title
                alertMessage = message
            }

            var reclaimHotkeyCallCount = 0
            func reclaimHotkeyIfFreed() {
                reclaimHotkeyCallCount += 1
            }
        }

        let originalFirstRun = UserDefaults.standard.object(forKey: FirstRunManager.userDefaultsKey)
        let originalAutoStart = UserDefaults.standard.object(forKey: "lightspot_auto_start_enabled")

        FirstRunManager.resetFirstRunForTesting()
        assertTrue(FirstRunManager.isFirstRun, "isFirstRun is true after reset")

        FirstRunManager.markFirstRunCompleted()
        assertTrue(!FirstRunManager.isFirstRun, "isFirstRun is false after markFirstRunCompleted")

        FirstRunManager.resetFirstRunForTesting()
        let mockDelegate = MockFirstRunDelegate()
        // promptDelay: -1 skips the UI modal prompt during headless unit tests
        FirstRunManager.handleFirstRunIfNeeded(delegate: mockDelegate, promptDelay: -1)

        assertTrue(!FirstRunManager.isFirstRun, "isFirstRun is false after handleFirstRunIfNeeded")
        assertTrue(AutoStartManager.isEnabled, "AutoStartManager is enabled on first run")
        // This runner is a bare executable: registering it would list "test_engine" under Login Items.
        assertTrue(!AutoStartManager.canRegisterLoginItem, "A binary outside an .app bundle never registers")
        assertTrue(SMAppService.mainApp.status != .enabled, "The test runner is not a login item")
        assertEqual(mockDelegate.rebuildMenuCallCount, 1, "rebuildMenu called on first run")

        // Second run must be a no-op
        FirstRunManager.handleFirstRunIfNeeded(delegate: mockDelegate, promptDelay: -1)
        assertEqual(mockDelegate.rebuildMenuCallCount, 1, "rebuildMenu not called again on subsequent run")

        // Restore original state
        if let original = originalFirstRun {
            UserDefaults.standard.set(original, forKey: FirstRunManager.userDefaultsKey)
        } else {
            FirstRunManager.resetFirstRunForTesting()
        }
        if let originalAuto = originalAutoStart {
            UserDefaults.standard.set(originalAuto, forKey: "lightspot_auto_start_enabled")
        } else {
            UserDefaults.standard.removeObject(forKey: "lightspot_auto_start_enabled")
        }
        print("✅ FirstRunManager passed all tests!\n")
    }

    // MARK: - Test 29: Spotlight symbolic-hotkey entry handling
    //
    // Guards the three ways disabling ⌘Space used to fail silently: only hotkey 64
    // being touched, a missing entry being `Set` (which errors) instead of created,
    // and an existing custom key binding being destroyed on the way through.

    static func testSpotlightShortcutState() {
        print("Testing SpotlightManager shortcut state...")

        assertEqual(SpotlightManager.spotlightHotkeyIDs, [64, 65],
                    "Both Spotlight hotkey IDs are managed (65 is ⌥⌘Space)")
        assertEqual(SpotlightManager.defaultHotkeyParameters(for: 64), [32, 49, 1_048_576],
                    "Hotkey 64 defaults to ⌘Space")
        assertEqual(SpotlightManager.defaultHotkeyParameters(for: 65), [32, 49, 1_572_864],
                    "Hotkey 65 defaults to ⌥⌘Space")

        // An absent entry means the factory default, and Spotlight ships enabled.
        assertTrue(SpotlightManager.isHotkeyEntryEnabled(nil), "Missing entry reads as enabled")
        assertTrue(SpotlightManager.isHotkeyEntryEnabled([String: Any]()), "Empty entry reads as enabled")
        assertTrue(SpotlightManager.isHotkeyEntryEnabled(["enabled": true]), "CFBoolean true")
        assertTrue(!SpotlightManager.isHotkeyEntryEnabled(["enabled": false]), "CFBoolean false")
        // `defaults write -int 0` stores a number, not a boolean.
        assertTrue(!SpotlightManager.isHotkeyEntryEnabled(["enabled": NSNumber(value: 0)]),
                   "CFNumber 0 reads as disabled")
        assertTrue(SpotlightManager.isHotkeyEntryEnabled(["enabled": NSNumber(value: 1)]),
                   "CFNumber 1 reads as enabled")

        // Disabling writes both IDs, not just 64.
        let fromEmpty = SpotlightManager.hotkeyRoot([:], settingEnabled: false)
        for id in SpotlightManager.spotlightHotkeyIDs {
            let entry = fromEmpty[String(id)] as? [String: Any]
            assertTrue(entry != nil, "Entry \(id) is created when absent")
            assertTrue(!SpotlightManager.isHotkeyEntryEnabled(entry), "Entry \(id) is disabled")
            // A missing `value` has to be filled in: an `enabled`-only entry is inert,
            // so a later restore would produce a shortcut that does nothing.
            let value = entry?["value"] as? [String: Any]
            assertTrue(value != nil, "Entry \(id) gets a key binding")
            assertEqual(value?["type"] as? String, "standard", "Entry \(id) binding type")
            assertEqual(value?["parameters"] as? [Int],
                        SpotlightManager.defaultHotkeyParameters(for: id),
                        "Entry \(id) binding parameters")
        }

        // A user's own key binding must survive the toggle untouched. Someone who
        // remapped Spotlight to ⌥Space should get ⌥Space back when they restore.
        let custom: [String: Any] = [
            "64": ["enabled": true,
                   "value": ["type": "standard", "parameters": [32, 49, 524_288]] as [String: Any]] as [String: Any],
            "32": ["enabled": true] as [String: Any],
        ]
        let disabled = SpotlightManager.hotkeyRoot(custom, settingEnabled: false)
        let keptBinding = (disabled["64"] as? [String: Any])?["value"] as? [String: Any]
        assertEqual(keptBinding?["parameters"] as? [Int], [32, 49, 524_288],
                    "An existing custom key binding is preserved")
        assertTrue(!SpotlightManager.isHotkeyEntryEnabled(disabled["64"]), "Custom entry still gets disabled")

        // Unrelated hotkeys (Mission Control, screenshots, …) must not be rewritten.
        assertTrue(SpotlightManager.isHotkeyEntryEnabled(disabled["32"]), "Unrelated hotkey 32 untouched")
        assertEqual(disabled.count, 3, "Only the Spotlight IDs are added")

        // Re-enabling is symmetric and keeps the binding.
        let reEnabled = SpotlightManager.hotkeyRoot(disabled, settingEnabled: true)
        for id in SpotlightManager.spotlightHotkeyIDs {
            assertTrue(SpotlightManager.isHotkeyEntryEnabled(reEnabled[String(id)]),
                       "Entry \(id) is enabled again")
        }
        assertEqual(((reEnabled["64"] as? [String: Any])?["value"] as? [String: Any])?["parameters"] as? [Int],
                    [32, 49, 524_288], "Restore keeps the custom binding")

        // The onboarding summary must not announce a change macOS refused.
        let refused = SpotlightManager.ApplyResult(shortcut: false, service: true, indexing: true)
        let refusedSummary = FirstRunManager.summary(for: refused)
        assertTrue(refusedSummary.contains("Unchanged"), "A refused shortcut write is reported as unchanged")
        assertTrue(!refusedSummary.contains("primary launcher"),
                   "A refused shortcut write is not reported as full success")

        let allDone = SpotlightManager.ApplyResult(shortcut: true, service: true, indexing: true)
        let doneSummary = FirstRunManager.summary(for: allDone)
        assertTrue(!doneSummary.contains("Unchanged"), "A fully applied change reports no leftovers")
        assertTrue(doneSummary.contains("primary launcher"), "A fully applied change reports success")

        // Indexing left out of the request is left out of the summary.
        let noIndexing = SpotlightManager.ApplyResult(shortcut: true, service: true, indexing: nil)
        assertTrue(!FirstRunManager.summary(for: noIndexing).contains("File Indexing"),
                   "Indexing is omitted when it was not attempted")

        // Re-enabling the agent has to load and start it, not only clear the override:
        // after a login with it disabled launchd never loaded it, and `enable` alone
        // left Spotlight gone until the next login.
        let target = "gui/501/com.apple.Spotlight"
        let enable = SpotlightManager.serviceCommands(enabled: true, uid: 501)
        assertEqual(enable.first, ["enable", target], "Enabling clears the override first")
        assertEqual(enable.dropFirst().first, ["bootstrap", "gui/501", SpotlightManager.servicePlistPath],
                    "Then loads the agent into the GUI domain")
        assertEqual(enable.last, ["kickstart", target], "Then starts it now")
        assertTrue(FileManager.default.fileExists(atPath: SpotlightManager.servicePlistPath),
                   "The Spotlight agent plist exists where bootstrap looks for it")
        assertEqual(SpotlightManager.serviceCommands(enabled: false, uid: 501), [["disable", target]],
                    "Disabling only sets the override")

        print("✅ SpotlightManager shortcut state passed all tests!\n")
    }

    // MARK: - Test 34: a system shortcut sitting on Lightspot's key combination
    //
    // The quiet half of invariant 9. Carbon only refuses a combination another Carbon
    // owner holds; a symbolic hotkey lets the registration succeed and still acts on
    // the keystroke, so ⌃Space opens the panel *and* switches the input source. These
    // cover the reading of `AppleSymbolicHotKeys` that the menu note is built from.

    static func testSystemShortcutConflicts() {
        print("Testing SystemShortcutConflicts...")

        // 1. Every option maps to the mask macOS stores in `parameters[2]`.
        assertEqual(SystemShortcutConflicts.symbolicModifierMask(for: .commandSpace), 1_048_576, "⌘ mask")
        assertEqual(SystemShortcutConflicts.symbolicModifierMask(for: .commandShiftSpace), 1_179_648, "⌘⇧ mask")
        assertEqual(SystemShortcutConflicts.symbolicModifierMask(for: .optionSpace), 524_288, "⌥ mask")
        assertEqual(SystemShortcutConflicts.symbolicModifierMask(for: .controlSpace), 262_144, "⌃ mask")

        // 2. The watched entries, and their factory bindings. 64/65 must agree with
        // the defaults SpotlightManager writes, or the two would disagree about what
        // "untouched" means.
        assertEqual(SystemShortcutConflicts.spaceShortcuts.map(\.id), [60, 61, 64, 65],
                    "Input-source pair and Spotlight pair are watched")
        for shortcut in SystemShortcutConflicts.spaceShortcuts where shortcut.id >= 64 {
            assertEqual(SpotlightManager.defaultHotkeyParameters(for: shortcut.id),
                        [32, SystemShortcutConflicts.spaceKeyCode, shortcut.factoryModifiers],
                        "Entry \(shortcut.id) factory binding matches SpotlightManager")
        }
        // ⌃Space and ⌃⌥Space, as measured on a stock Mac.
        assertEqual(SystemShortcutConflicts.spaceShortcuts.first?.factoryModifiers, 262_144, "Entry 60 is ⌃Space")
        assertEqual(SystemShortcutConflicts.spaceShortcuts.dropFirst().first?.factoryModifiers, 786_432,
                    "Entry 61 is ⌃⌥Space")

        // 3. `parameters` has to survive both ways a CFNumber array bridges in.
        assertEqual(SystemShortcutConflicts.parameters(of: nil), nil, "No entry, no parameters")
        assertEqual(SystemShortcutConflicts.parameters(of: ["enabled": true]), nil, "No value dict")
        let asInts: [String: Any] = ["value": ["parameters": [32, 49, 262_144]] as [String: Any]]
        assertEqual(SystemShortcutConflicts.parameters(of: asInts), [32, 49, 262_144], "Int array")
        let asNumbers: [String: Any] = ["value": ["parameters": [NSNumber(value: 32), NSNumber(value: 49), NSNumber(value: 262_144)]] as [String: Any]]
        assertEqual(SystemShortcutConflicts.parameters(of: asNumbers), [32, 49, 262_144], "NSNumber array")
        let notNumbers: [String: Any] = ["value": ["parameters": ["32", "49", "262144"]] as [String: Any]]
        assertEqual(SystemShortcutConflicts.parameters(of: notNumbers), nil, "Strings are not a binding")

        // 4. Reading one entry's Space binding.
        let factory = 262_144
        assertEqual(SystemShortcutConflicts.spaceModifiers(of: nil, factory: factory), factory,
                    "A missing entry means the factory binding")
        assertEqual(SystemShortcutConflicts.spaceModifiers(of: [String: Any](), factory: factory), factory,
                    "An entry with no value means the factory binding")
        assertEqual(SystemShortcutConflicts.spaceModifiers(of: ["enabled": false], factory: factory), nil,
                    "A disabled entry holds nothing")
        assertEqual(SystemShortcutConflicts.spaceModifiers(of: ["enabled": NSNumber(value: 0)], factory: factory), nil,
                    "`defaults write -int 0` also reads as disabled")
        let remapped: [String: Any] = ["enabled": true,
                                       "value": ["parameters": [32, 49, 524_288]] as [String: Any]]
        assertEqual(SystemShortcutConflicts.spaceModifiers(of: remapped, factory: factory), 524_288,
                    "A custom binding wins over the factory one")
        let otherKey: [String: Any] = ["enabled": true,
                                       "value": ["parameters": [9, 48, 262_144]] as [String: Any]]
        assertEqual(SystemShortcutConflicts.spaceModifiers(of: otherKey, factory: factory), nil,
                    "Remapped off Space entirely, so no collision")
        let truncated: [String: Any] = ["enabled": true,
                                        "value": ["parameters": [32, 49]] as [String: Any]]
        assertEqual(SystemShortcutConflicts.spaceModifiers(of: truncated, factory: factory), nil,
                    "A short parameters array is not a binding")

        // 5. A stock Mac: no entries written at all, every default live. ⌃Space and
        // ⌘Space are taken; ⌥Space and ⌘⇧Space are free (65 is ⌥⌘Space, not ⌥Space).
        let stock: [String: Any] = [:]
        assertEqual(SystemShortcutConflicts.conflict(for: .controlSpace, in: stock)?.id, 60,
                    "⌃Space is the previous-input-source shortcut")
        assertEqual(SystemShortcutConflicts.conflict(for: .controlSpace, in: stock)?.note,
                    "also switches input source", "…and the menu says what it does")
        assertEqual(SystemShortcutConflicts.conflict(for: .commandSpace, in: stock)?.id, 64,
                    "⌘Space is Spotlight")
        assertEqual(SystemShortcutConflicts.conflict(for: .optionSpace, in: stock)?.id, nil, "⌥Space is free")
        assertEqual(SystemShortcutConflicts.conflict(for: .commandShiftSpace, in: stock)?.id, nil,
                    "⌘⇧Space is free")
        assertEqual(SystemShortcutConflicts.conflicts(in: stock).count, 2, "Two options collide on a stock Mac")
        assertEqual(SystemShortcutConflicts.conflicts(in: stock)[HotkeyOption.controlSpace.rawValue]?.id, 60,
                    "The snapshot is keyed by raw value")

        // 6. Turning the system shortcut off clears the warning — including the one
        // Lightspot itself turns off when it disables Spotlight's ⌘Space.
        let quiet = SpotlightManager.hotkeyRoot(["60": ["enabled": false] as [String: Any]], settingEnabled: false)
        assertEqual(SystemShortcutConflicts.conflicts(in: quiet).count, 0, "Nothing collides once the entries are off")

        // 7. A user who remapped input-source switching to ⌥Space moves the collision
        // with it, which is why the entry's own binding is read instead of assumed.
        let moved: [String: Any] = ["60": ["enabled": true,
                                           "value": ["parameters": [32, 49, 524_288]] as [String: Any]] as [String: Any]]
        assertEqual(SystemShortcutConflicts.conflict(for: .optionSpace, in: moved)?.id, 60, "⌥Space now collides")
        assertEqual(SystemShortcutConflicts.conflict(for: .controlSpace, in: moved)?.id, nil, "⌃Space is free again")

        print("✅ SystemShortcutConflicts passed all tests!\n")
    }

    // MARK: - Test 30: UpdateManager (version maths, release parsing, install gate)

    static func testUpdateManager() {
        print("Testing UpdateManager...")

        // --- Version parsing & ordering ---
        assertEqual(SemanticVersion("1.2.3")?.description, "1.2.3", "Plain version")
        assertEqual(SemanticVersion("v1.2.3")?.description, "1.2.3", "Leading v is stripped")
        assertEqual(SemanticVersion("V2.0.0")?.description, "2.0.0", "Capital V is stripped")
        assertTrue(SemanticVersion("")?.description == nil, "Empty string is not a version")
        assertTrue(SemanticVersion("v")?.description == nil, "Bare v is not a version")
        assertTrue(SemanticVersion("nightly")?.description == nil, "Words are not versions")
        assertTrue(SemanticVersion("1.2.x")?.description == nil, "Non-numeric components are rejected")

        assertTrue(SemanticVersion("1.2.3")! < SemanticVersion("1.2.4")!, "Patch ordering")
        assertTrue(SemanticVersion("1.2.9")! < SemanticVersion("1.10.0")!, "Minor compares numerically, not as text")
        assertTrue(SemanticVersion("1.9.0")! < SemanticVersion("2.0.0")!, "Major ordering")
        assertTrue(SemanticVersion("1.2")! == SemanticVersion("1.2.0")!, "Missing components count as zero")
        assertTrue(SemanticVersion("1.2.0")! == SemanticVersion("1.2.0.0")!, "Trailing zeros are equal")
        assertTrue(!(SemanticVersion("1.2.3")! < SemanticVersion("1.2.3")!), "A version is not newer than itself")
        // A pre-release precedes its final release, so 1.3.0-beta must not beat 1.3.0.
        assertTrue(SemanticVersion("1.3.0-beta.1")! < SemanticVersion("1.3.0")!, "Pre-release sorts below release")
        assertTrue(SemanticVersion("1.2.9")! < SemanticVersion("1.3.0-beta.1")!, "Pre-release still beats an older release")

        // --- Download host allowlist ---
        assertTrue(UpdateManager.isAllowedDownloadHost(URL(string: "https://github.com/openhoangnc/mac-lightspot/releases/download/v1/Lightspot.zip")!),
                   "github.com over HTTPS is allowed")
        assertTrue(UpdateManager.isAllowedDownloadHost(URL(string: "https://objects.githubusercontent.com/x")!),
                   "GitHub's object store is allowed")
        assertTrue(!UpdateManager.isAllowedDownloadHost(URL(string: "http://github.com/x.zip")!),
                   "Plain HTTP is refused")
        assertTrue(!UpdateManager.isAllowedDownloadHost(URL(string: "https://evil.example.com/Lightspot.zip")!),
                   "An unrelated host is refused")
        // Suffix matching would wave this through; the check is on the whole host.
        assertTrue(!UpdateManager.isAllowedDownloadHost(URL(string: "https://github.com.evil.example/x.zip")!),
                   "A look-alike host is refused")

        // --- Release payload parsing ---
        let payload = """
        {
          "tag_name": "v1.4.0",
          "html_url": "https://github.com/openhoangnc/mac-lightspot/releases/tag/v1.4.0",
          "body": "Fixes the Spotlight shortcut.",
          "assets": [
            {"name": "Lightspot.zip", "size": 2411724,
             "browser_download_url": "https://github.com/openhoangnc/mac-lightspot/releases/download/v1.4.0/Lightspot.zip"}
          ]
        }
        """.data(using: .utf8)!

        guard let release = try? UpdateManager.parseRelease(from: payload) else {
            print("❌ FAIL: parseRelease rejected a valid payload")
            exit(1)
        }
        assertEqual(release.displayVersion, "1.4.0", "Version read from the tag")
        assertEqual(release.tagName, "v1.4.0", "Tag kept verbatim for skip bookkeeping")
        assertEqual(release.assetSize, 2411724, "Asset size parsed")
        assertEqual(release.notes, "Fixes the Spotlight shortcut.", "Release notes parsed")
        assertTrue(release.pageURL?.absoluteString.hasSuffix("tag/v1.4.0") == true, "Release page parsed")

        // A release whose asset points off-GitHub must be refused outright.
        let offsiteAsset = """
        {"tag_name": "v9.9.9", "assets": [
          {"name": "Lightspot.zip", "browser_download_url": "https://evil.example.com/Lightspot.zip"}]}
        """.data(using: .utf8)!
        assertTrue((try? UpdateManager.parseRelease(from: offsiteAsset)) == nil,
                   "An off-GitHub download URL is refused")

        let noAsset = #"{"tag_name": "v1.5.0", "assets": []}"#.data(using: .utf8)!
        assertTrue((try? UpdateManager.parseRelease(from: noAsset)) == nil, "A release with no asset is refused")

        let badTag = #"{"tag_name": "nightly", "assets": []}"#.data(using: .utf8)!
        assertTrue((try? UpdateManager.parseRelease(from: badTag)) == nil, "A non-version tag is refused")

        assertTrue((try? UpdateManager.parseRelease(from: Data("not json".utf8))) == nil, "Garbage is refused")

        // --- The download for this Mac ---
        // The updaters of 1.2.0 to 1.3.9 download exactly this name, so it never changes.
        assertEqual(UpdateManager.assetName, "Lightspot.zip", "The universal build keeps its name")
        assertEqual(MacArchitecture.arm64.assetName, "Lightspot-arm64.zip", "Apple silicon's build")
        assertEqual(MacArchitecture.x86_64.assetName, "Lightspot-x86_64.zip", "Intel's build")
        // This Mac's architecture is the one sysctl reports, as install.sh reads it.
        let sysctl = Process()
        sysctl.executableURL = URL(fileURLWithPath: "/usr/sbin/sysctl")
        sysctl.arguments = ["-n", "hw.optional.arm64"]
        let sysctlOut = Pipe()
        sysctl.standardOutput = sysctlOut
        sysctl.standardError = FileHandle.nullDevice
        try? sysctl.run()
        let sysctlText = String(data: sysctlOut.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        sysctl.waitUntilExit()
        assertEqual(MacArchitecture.current, sysctlText == "1" ? .arm64 : .x86_64,
                    "This Mac's architecture comes from hw.optional.arm64")

        func asset(_ name: String, size: Int) -> String {
            "{\"name\": \"\(name)\", \"size\": \(size), \"browser_download_url\": "
                + "\"https://github.com/openhoangnc/mac-lightspot/releases/download/v1.4.0/\(name)\"}"
        }
        func releaseFeed(_ assets: [String]) -> Data {
            Data("{\"tag_name\": \"v1.4.0\", \"assets\": [\(assets.joined(separator: ", "))]}".utf8)
        }
        func chosen(_ assets: [String], _ architecture: MacArchitecture) -> String? {
            (try? UpdateManager.parseRelease(from: releaseFeed(assets), architecture: architecture))?
                .downloadURL.lastPathComponent
        }
        let dsymAsset = asset("Lightspot.app.dSYM.zip", size: 41_000_000)
        let universalAsset = asset("Lightspot.zip", size: 5_100_000)
        let armAsset = asset("Lightspot-arm64.zip", size: 2_300_000)
        let intelAsset = asset("Lightspot-x86_64.zip", size: 2_800_000)

        // From 1.4.0 a release has all four, in whatever order GitHub lists them.
        let fourAssets = [dsymAsset, universalAsset, intelAsset, armAsset]
        assertEqual(chosen(fourAssets, .arm64), "Lightspot-arm64.zip", "Apple silicon takes its own build")
        assertEqual(chosen(fourAssets, .x86_64), "Lightspot-x86_64.zip", "Intel takes its own build")
        assertEqual(chosen([armAsset, intelAsset, universalAsset, dsymAsset], .x86_64), "Lightspot-x86_64.zip",
                    "The order of the list doesn't matter")
        assertEqual((try? UpdateManager.parseRelease(from: releaseFeed(fourAssets), architecture: .arm64))?.assetSize,
                    2_300_000, "The size the prompt shows is the chosen build's")
        // A release up to 1.3.9 has the universal build alone, or with the dSYM listed first.
        assertEqual(chosen([universalAsset], .arm64), "Lightspot.zip", "An old release: Apple silicon takes the universal build")
        assertEqual(chosen([universalAsset], .x86_64), "Lightspot.zip", "An old release: Intel takes the universal build")
        assertEqual(chosen([dsymAsset, universalAsset], .arm64), "Lightspot.zip", "A dSYM listed first is never taken (arm64)")
        assertEqual(chosen([dsymAsset, universalAsset], .x86_64), "Lightspot.zip", "A dSYM listed first is never taken (x86_64)")
        // The last fallback, any other zip, never takes the dSYM or the other Mac's build.
        assertEqual(chosen([dsymAsset], .arm64), nil, "A release with only a dSYM has no download")
        assertEqual(chosen([asset("lightspot.app.dsym.zip", size: 1)], .x86_64), nil, "Nor in another case")
        assertEqual(chosen([dsymAsset, intelAsset], .arm64), nil, "Apple silicon never falls back to the Intel build")
        assertEqual(chosen([dsymAsset, armAsset], .x86_64), nil, "Intel never falls back to Apple silicon's build")
        assertEqual(chosen([dsymAsset, intelAsset, asset("Lightspot-1.4.0.zip", size: 1)], .arm64), "Lightspot-1.4.0.zip",
                    "Any other zip is still the last fallback")
        // The allowlist holds for the chosen asset: an off-GitHub build for this Mac refuses
        // the release instead of falling back to another asset.
        let offsiteOwn = #"{"name": "Lightspot-arm64.zip", "browser_download_url": "https://evil.example.com/Lightspot-arm64.zip"}"#
        assertEqual(chosen([universalAsset, offsiteOwn], .arm64), nil, "An off-GitHub build for this Mac is refused")
        assertEqual(chosen([universalAsset, offsiteOwn], .x86_64), "Lightspot.zip", "The other Mac's asset is not looked at")

        // --- Check outcome ---
        let ok = HTTPURLResponse(url: URL(string: "https://api.github.com/x")!,
                                 statusCode: 200, httpVersion: nil, headerFields: nil)!

        switch UpdateManager.evaluate(data: payload, response: ok, error: nil, current: "1.3.0") {
        case .available(let found): assertEqual(found.displayVersion, "1.4.0", "A newer release is offered")
        default: print("❌ FAIL: expected an available update"); exit(1)
        }

        switch UpdateManager.evaluate(data: payload, response: ok, error: nil, current: "1.4.0") {
        case .upToDate(let current): assertEqual(current, "1.4.0", "An equal version is up to date")
        default: print("❌ FAIL: expected upToDate for an equal version"); exit(1)
        }

        // Never walk backwards: a newer local build must not be "updated" to an older release.
        switch UpdateManager.evaluate(data: payload, response: ok, error: nil, current: "2.0.0") {
        case .upToDate: break
        default: print("❌ FAIL: a downgrade was offered as an update"); exit(1)
        }

        let rateLimited = HTTPURLResponse(url: URL(string: "https://api.github.com/x")!,
                                          statusCode: 403, httpVersion: nil, headerFields: nil)!
        switch UpdateManager.evaluate(data: payload, response: rateLimited, error: nil, current: "1.0.0") {
        case .failed(let message): assertTrue(message.contains("rate-limited"), "403 is reported as rate limiting")
        default: print("❌ FAIL: expected a failure for HTTP 403"); exit(1)
        }

        let missing = HTTPURLResponse(url: URL(string: "https://api.github.com/x")!,
                                      statusCode: 404, httpVersion: nil, headerFields: nil)!
        switch UpdateManager.evaluate(data: payload, response: missing, error: nil, current: "1.0.0") {
        case .failed: break
        default: print("❌ FAIL: expected a failure for HTTP 404"); exit(1)
        }

        switch UpdateManager.evaluate(data: nil, response: ok, error: nil, current: "1.0.0") {
        case .failed: break
        default: print("❌ FAIL: expected a failure for an empty body"); exit(1)
        }

        switch UpdateManager.evaluate(data: releaseFeed(fourAssets), response: ok, error: nil,
                                      current: "1.3.9", architecture: .x86_64) {
        case .available(let found):
            assertEqual(found.downloadURL.lastPathComponent, "Lightspot-x86_64.zip", "The check offers this Mac's build")
        default: print("❌ FAIL: expected an available update with four assets"); exit(1)
        }

        // --- Bundle validation gate ---
        // Releases carry no Developer ID signature, so these checks are the whole gate.
        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appendingPathComponent("lightspot-update-test-\(UUID().uuidString)")

        /// The first bytes of a Mach-O executable holding `architectures`: a thin 64-bit
        /// header for one (little-endian, as both build), a universal one listing each for
        /// several. The updater reads nothing past them.
        func machO(_ architectures: [MacArchitecture], wide: Bool = false) -> Data {
            func big(_ value: UInt32) -> [UInt8] { [24, 16, 8, 0].map { UInt8((value >> UInt32($0)) & 0xFF) } }
            func little(_ value: UInt32) -> [UInt8] { [0, 8, 16, 24].map { UInt8((value >> UInt32($0)) & 0xFF) } }
            if architectures.count == 1 {
                // mach_header_64: magic, cputype, cpusubtype, filetype (MH_EXECUTE), then zeros.
                return Data(little(0xFEED_FACF) + little(architectures[0].cpuType) + little(0) + little(2)
                            + [UInt8](repeating: 0, count: 16))
            }
            var bytes = big(wide ? 0xCAFE_BABF : 0xCAFE_BABE) + big(UInt32(architectures.count))
            for (index, architecture) in architectures.enumerated() {
                // fat_arch: cputype, cpusubtype, offset, size, align; fat_arch_64 has 64-bit
                // offset and size, and a reserved word.
                let offset = UInt32(0x4000 * (index + 1))
                bytes += big(architecture.cpuType) + big(0)
                bytes += wide ? big(0) + big(offset) + big(0) + big(0x1000) + big(14) + big(0)
                              : big(offset) + big(0x1000) + big(14)
            }
            return Data(bytes)
        }
        let universalBinary = machO([.arm64, .x86_64])

        func makeBundle(identifier: String, version: String, executable: Data?) -> URL {
            let bundle = sandbox.appendingPathComponent("\(UUID().uuidString)/Lightspot.app")
            let macos = bundle.appendingPathComponent("Contents/MacOS")
            try? fm.createDirectory(at: macos, withIntermediateDirectories: true)
            let info: [String: Any] = [
                "CFBundleIdentifier": identifier,
                "CFBundleExecutable": "Lightspot",
                "CFBundleShortVersionString": version,
            ]
            (info as NSDictionary).write(to: bundle.appendingPathComponent("Contents/Info.plist"),
                                         atomically: true)
            if let executable {
                let binary = macos.appendingPathComponent("Lightspot")
                fm.createFile(atPath: binary.path, contents: executable)
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
            }
            return bundle
        }

        let expected = SemanticVersion("1.4.0")!
        let good = makeBundle(identifier: "com.lightspot.app", version: "1.4.0", executable: universalBinary)
        assertTrue(UpdateManager.validate(bundle: good, expected: expected, architecture: .arm64, fileManager: fm) == nil,
                   "A matching Lightspot bundle is accepted")

        let imposter = makeBundle(identifier: "com.example.evil", version: "1.4.0", executable: universalBinary)
        assertTrue(UpdateManager.validate(bundle: imposter, expected: expected, architecture: .arm64, fileManager: fm) != nil,
                   "A bundle with a different identifier is refused")

        let wrongVersion = makeBundle(identifier: "com.lightspot.app", version: "1.3.0", executable: universalBinary)
        assertTrue(UpdateManager.validate(bundle: wrongVersion, expected: expected, architecture: .arm64, fileManager: fm) != nil,
                   "A bundle whose version differs from the release is refused")

        let noBinary = makeBundle(identifier: "com.lightspot.app", version: "1.4.0", executable: nil)
        assertTrue(UpdateManager.validate(bundle: noBinary, expected: expected, architecture: .arm64, fileManager: fm) != nil,
                   "A bundle with no runnable executable is refused")

        assertTrue(UpdateManager.validate(bundle: sandbox.appendingPathComponent("Nope.app"),
                                          expected: expected, architecture: .arm64, fileManager: fm) != nil,
                   "A missing bundle is refused")

        // --- The unpacked build must hold this Mac's architecture ---
        let armCPU = MacArchitecture.arm64.cpuType, intelCPU = MacArchitecture.x86_64.cpuType
        assertEqual(armCPU, 0x0100_000C, "CPU_TYPE_ARM64")
        assertEqual(intelCPU, 0x0100_0007, "CPU_TYPE_X86_64")
        assertEqual(UpdateManager.machOCPUTypes(header: machO([.arm64])), [armCPU], "A thin header names its architecture")
        assertEqual(UpdateManager.machOCPUTypes(header: machO([.x86_64])), [intelCPU], "A thin Intel header")
        assertEqual(UpdateManager.machOCPUTypes(header: universalBinary), [armCPU, intelCPU],
                    "A universal header lists each slice")
        assertEqual(UpdateManager.machOCPUTypes(header: machO([.x86_64, .arm64], wide: true)), [intelCPU, armCPU],
                    "A 64-bit universal header too")
        assertEqual(UpdateManager.machOCPUTypes(header: Data("#!/bin/sh\n".utf8)), nil, "A script is not Mach-O")
        assertEqual(UpdateManager.machOCPUTypes(header: Data([0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, 0x34])), nil,
                    "A Java class file shares the universal magic; its 52 \"slices\" are refused")
        assertEqual(UpdateManager.machOCPUTypes(header: Data(universalBinary.prefix(20))), nil,
                    "A universal header cut short is refused")
        assertEqual(UpdateManager.machOCPUTypes(header: Data([0xCF, 0xFA, 0xED, 0xFE])), nil,
                    "A thin header cut short is refused")
        // A real Mach-O: this runner, built for the architecture it runs as.
        #if arch(arm64)
        let runnerCPU = armCPU
        #else
        let runnerCPU = intelCPU
        #endif
        assertTrue(UpdateManager.machOCPUTypes(of: Bundle.main.executableURL!)?.contains(runnerCPU) == true,
                   "The runner's own executable holds its architecture")

        let armBuild = makeBundle(identifier: "com.lightspot.app", version: "1.4.0", executable: machO([.arm64]))
        let intelBuild = makeBundle(identifier: "com.lightspot.app", version: "1.4.0", executable: machO([.x86_64]))
        let scriptBuild = makeBundle(identifier: "com.lightspot.app", version: "1.4.0", executable: Data("#!/bin/sh\n".utf8))
        func refusal(_ bundle: URL, _ architecture: MacArchitecture) -> String? {
            UpdateManager.validate(bundle: bundle, expected: expected, architecture: architecture, fileManager: fm)
        }
        assertEqual(refusal(armBuild, .arm64), nil, "Apple silicon's build is accepted on Apple silicon")
        assertEqual(refusal(intelBuild, .x86_64), nil, "The Intel build is accepted on an Intel Mac")
        assertEqual(refusal(good, .arm64), nil, "The universal build is accepted on Apple silicon")
        assertEqual(refusal(good, .x86_64), nil, "The universal build is accepted on an Intel Mac")
        assertEqual(refusal(intelBuild, .arm64), "The downloaded build is for Intel only; this Mac has Apple silicon.",
                    "The Intel build is refused on Apple silicon")
        assertEqual(refusal(armBuild, .x86_64), "The downloaded build is for Apple silicon only; this Mac has Intel.",
                    "Apple silicon's build is refused on an Intel Mac")
        assertEqual(refusal(scriptBuild, .arm64), "The downloaded executable is not a Mac program.",
                    "An executable that isn't Mach-O is refused")
        // arm64 and arm64e share CPU_TYPE_ARM64: two slices, one name.
        let twoArmSlices = makeBundle(identifier: "com.lightspot.app", version: "1.4.0", executable: machO([.arm64, .arm64]))
        assertEqual(refusal(twoArmSlices, .x86_64), "The downloaded build is for Apple silicon only; this Mac has Intel.",
                    "The refusal names each kind of Mac once")

        // stageDownload runs the check on what it unpacks.
        func zipped(_ bundle: URL) -> URL {
            let archive = sandbox.appendingPathComponent("\(UUID().uuidString).zip")
            let ditto = Process()
            ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            ditto.arguments = ["-c", "-k", "--keepParent", bundle.path, archive.path]
            try? ditto.run()
            ditto.waitUntilExit()
            return archive
        }
        let fromGitHub = HTTPURLResponse(url: URL(string: "https://release-assets.githubusercontent.com/x")!,
                                         statusCode: 200, httpVersion: nil, headerFields: nil)!
        let stageDestination = sandbox.appendingPathComponent("Applications/Lightspot.app")
        switch UpdateManager.stageDownload(location: zipped(intelBuild), response: fromGitHub, error: nil,
                                           expected: expected, architecture: .arm64, destination: stageDestination) {
        case .failure(let message):
            assertTrue(message.contains("for Intel only"), "An Intel download is refused on Apple silicon: \(message)")
        case .success(let staged):
            try? fm.removeItem(at: staged.workDirectory)
            print("❌ FAIL: an Intel download was staged for Apple silicon"); exit(1)
        }
        switch UpdateManager.stageDownload(location: zipped(armBuild), response: fromGitHub, error: nil,
                                           expected: expected, architecture: .arm64, destination: stageDestination) {
        case .success(let staged):
            assertEqual(staged.bundle.lastPathComponent, "Lightspot.app", "Apple silicon's download is staged")
            try? fm.removeItem(at: staged.workDirectory)
        case .failure(let message):
            print("❌ FAIL: Apple silicon's download was refused: \(message)"); exit(1)
        }

        // findAppBundle copes with the archive layout `ditto` produces.
        let nested = sandbox.appendingPathComponent("nested", isDirectory: true)
        try? fm.createDirectory(at: nested.appendingPathComponent("Lightspot.app"), withIntermediateDirectories: true)
        assertEqual(UpdateManager.findAppBundle(in: nested, fileManager: fm)?.lastPathComponent,
                    "Lightspot.app", "The app bundle is found at the archive root")

        // --- Swap helper script ---
        assertEqual(UpdateManager.shellQuote("/Applications/Lightspot.app"),
                    "'/Applications/Lightspot.app'", "Ordinary paths are single-quoted")
        // A quote in a path must not be able to break out of the script.
        assertEqual(UpdateManager.shellQuote("/tmp/it's here"), "'/tmp/it'\\''s here'",
                    "An embedded quote is escaped")

        let script = UpdateManager.installerScript(pid: 4242,
                                                   stagedBundle: "/tmp/stage/Lightspot.app",
                                                   destination: "/Applications/Lightspot.app",
                                                   workDirectory: "/tmp/stage",
                                                   helperDirectory: "/tmp/helper",
                                                   uid: 501,
                                                   privileged: false)
        assertTrue(script.contains("kill -0 4242"), "The helper waits out the running app after the swap")
        assertTrue(!script.contains("kill -9"), "The helper never kills the running app: it quits once the new build is up")
        assertTrue(script.contains("/usr/bin/ditto '/tmp/stage/Lightspot.app' '/Applications/Lightspot.app'"),
                   "The helper copies the staged bundle over the installed one")
        assertTrue(script.contains("mv '/Applications/Lightspot.app' '/Applications/Lightspot.app.lightspot-old'"),
                   "The helper keeps the old bundle for rollback")
        assertTrue(script.contains("codesign --force --deep --sign -"),
                   "The helper re-signs ad-hoc, which a plain copy does not preserve")
        assertTrue(script.contains("xattr -dr com.apple.quarantine"), "The helper clears quarantine")
        // Up to 1.3.2 the helper relaunched after the app had quit, and the first launch
        // of the new bundle sat in a Gatekeeper scan with no Lightspot on screen.
        assertTrue(!script.contains("/usr/bin/open"), "The helper does not relaunch: the running app starts the new build")
        assertTrue(script.contains("report swapped") && script.contains("'/tmp/helper/status'"),
                   "The helper reports the swap in its status file")
        assertTrue(script.contains("'/tmp/helper/restore'"), "The helper watches for a restore request")
        let swapIndex = script.range(of: "report swapped")!.lowerBound
        let waitIndex = script.range(of: "kill -0 4242")!.lowerBound
        assertTrue(swapIndex < waitIndex, "The swap happens before the running app quits, not after")
        assertTrue(script.contains("rm -rf '/tmp/stage'") && script.contains("rm -rf '/tmp/helper'"),
                   "The helper removes the staging folder and its own folder")
        assertTrue(!script.contains("chown"), "The unprivileged helper leaves ownership alone")

        let privileged = UpdateManager.installerScript(pid: 4242,
                                                       stagedBundle: "/tmp/stage/Lightspot.app",
                                                       destination: "/Applications/Lightspot.app",
                                                       workDirectory: "/tmp/stage",
                                                       helperDirectory: "/tmp/helper",
                                                       uid: 501,
                                                       privileged: true)
        assertTrue(privileged.contains("chown -R 501 '/Applications/Lightspot.app'"),
                   "The privileged helper hands the bundle back to the user")
        // The app, running as the user, starts the new build; a root helper never does.
        assertTrue(!privileged.contains("/usr/bin/open") && !privileged.contains("launchctl"),
                   "The privileged helper launches nothing as root")
        assertTrue(privileged.range(of: "chown")!.lowerBound < privileged.range(of: "report swapped")!.lowerBound,
                   "The bundle is the user's before the app is told to start it")

        // Regression: the check ran on URLSession.shared, which stored every release feed
        // in ~/Library/Caches/<bundle id>/Cache.db and its cookies in ~/Library/HTTPStorages.
        let updateSession = UpdateManager.session
        assertTrue(updateSession !== URLSession.shared, "The update check does not use the shared session")
        assertEqual(updateSession.configuration.urlCache?.diskCapacity ?? 0, 0,
                    "The update check never caches a response on disk")
        assertTrue(updateSession.configuration.httpCookieStorage !== HTTPCookieStorage.shared,
                   "The update check does not touch the persistent cookie store")

        try? fm.removeItem(at: sandbox)
        print("✅ UpdateManager passed all tests!\n")
    }

    // MARK: - Test 31b: update hand-over (swap while running, new build takes over)

    /// Runs the real helper script against fake bundles. A `sleep` stands in for the
    /// running Lightspot, so its exit is the old copy quitting.
    @MainActor
    static func testUpdateHandOver() {
        print("Testing update hand-over...")
        let fm = FileManager.default

        // --- Pure decisions ---
        assertEqual(UpdateManager.handOverStep(isTerminated: false, isFinishedLaunching: false, timedOut: false),
                    .waiting, "A copy still launching is waited for")
        assertEqual(UpdateManager.handOverStep(isTerminated: false, isFinishedLaunching: true, timedOut: false),
                    .launched, "A copy that finished launching takes over")
        assertEqual(UpdateManager.handOverStep(isTerminated: true, isFinishedLaunching: true, timedOut: false),
                    .failed("it quit while starting"), "A copy that died is a failed hand-over, even if it had launched")
        assertEqual(UpdateManager.handOverStep(isTerminated: false, isFinishedLaunching: false, timedOut: true),
                    .failed("it took too long to start"), "A copy that never finishes launching is a failed hand-over")
        assertTrue(UpdateManager.handOverTimeout >= 60, "The hand-over outlasts a first-launch Gatekeeper scan (30 s measured)")

        let arguments = SingleInstanceGuard.replacingArguments(pid: 4242)
        assertEqual(SingleInstanceGuard.replacedPID(arguments: ["/x/Lightspot"] + arguments), 4242,
                    "The new copy reads the PID it replaces")
        assertEqual(SingleInstanceGuard.replacedPID(arguments: ["/x/Lightspot"]), nil, "An ordinary launch replaces nothing")
        assertEqual(SingleInstanceGuard.replacedPID(arguments: ["/x/Lightspot", "--replacing"]), nil, "A flag without a PID is ignored")
        assertEqual(SingleInstanceGuard.replacedPID(arguments: ["/x/Lightspot", "--replacing", "abc"]), nil, "A malformed PID is ignored")

        // --- The helper script, for real ---
        let sandbox = fm.temporaryDirectory.appendingPathComponent("lightspot-handover-\(getpid())", isDirectory: true)
        try? fm.removeItem(at: sandbox)
        defer { try? fm.removeItem(at: sandbox) }

        func makeBundle(at url: URL, marker: String) {
            let macos = url.appendingPathComponent("Contents/MacOS", isDirectory: true)
            try? fm.createDirectory(at: macos, withIntermediateDirectories: true)
            fm.createFile(atPath: macos.appendingPathComponent("Lightspot").path,
                          contents: Data("#!/bin/sh\n# \(marker)\n".utf8),
                          attributes: [.posixPermissions: 0o755])
        }
        func marker(of url: URL) -> String? {
            guard let text = try? String(contentsOf: url.appendingPathComponent("Contents/MacOS/Lightspot"),
                                         encoding: .utf8) else { return nil }
            return text.contains("# new") ? "new" : text.contains("# old") ? "old" : "?"
        }
        func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while !condition() {
                if Date() >= deadline { return false }
                usleep(50_000)
            }
            return true
        }

        struct Run {
            let app: URL, rollback: URL, work: URL, helper: URL
            let runningApp: Process, script: Process
        }
        func start(_ name: String, stageNewBuild: Bool = true) -> Run {
            let root = sandbox.appendingPathComponent(name, isDirectory: true)
            let app = root.appendingPathComponent("Applications/Lightspot.app", isDirectory: true)
            let work = root.appendingPathComponent("stage", isDirectory: true)
            let helper = root.appendingPathComponent("helper", isDirectory: true)
            makeBundle(at: app, marker: "old")
            try? fm.createDirectory(at: work, withIntermediateDirectories: true)
            if stageNewBuild { makeBundle(at: work.appendingPathComponent("Lightspot.app"), marker: "new") }
            try? fm.createDirectory(at: helper, withIntermediateDirectories: true)

            let runningApp = Process()
            runningApp.executableURL = URL(fileURLWithPath: "/bin/sleep")
            runningApp.arguments = ["60"]
            try? runningApp.run()

            let body = UpdateManager.installerScript(pid: runningApp.processIdentifier,
                                                     stagedBundle: work.appendingPathComponent("Lightspot.app").path,
                                                     destination: app.path,
                                                     workDirectory: work.path,
                                                     helperDirectory: helper.path,
                                                     uid: getuid(),
                                                     privileged: false)
            let scriptURL = helper.appendingPathComponent("install.sh")
            try? body.write(to: scriptURL, atomically: true, encoding: .utf8)
            let script = Process()
            script.executableURL = URL(fileURLWithPath: "/bin/sh")
            script.arguments = [scriptURL.path]
            script.standardOutput = FileHandle.nullDevice
            script.standardError = FileHandle.nullDevice
            try? script.run()
            return Run(app: app, rollback: URL(fileURLWithPath: app.path + ".lightspot-old"),
                       work: work, helper: helper, runningApp: runningApp, script: script)
        }

        // 1. Success: the swap lands while the app still runs; its exit clears the rollback.
        let ok = start("ok")
        assertTrue(waitUntil(30) { UpdateManager.helperStatus(in: ok.helper) != nil }, "The helper reports the swap")
        assertEqual(UpdateManager.helperStatus(in: ok.helper), "swapped", "The swap succeeds")
        assertTrue(ok.runningApp.isRunning, "The running app is still up when the swap is reported")
        assertEqual(marker(of: ok.app), "new", "The new build is in place before the app quits")
        assertEqual(marker(of: ok.rollback), "old", "The old bundle is kept aside until the hand-over is over")
        assertTrue(!fm.fileExists(atPath: ok.work.path), "The staging folder is gone after the swap")
        assertTrue(ok.script.isRunning, "The helper waits for the hand-over")
        ok.runningApp.terminate()
        assertTrue(waitUntil(10) { !ok.script.isRunning }, "The helper finishes once the old copy has quit")
        assertEqual(marker(of: ok.app), "new", "The new build stays")
        assertTrue(!fm.fileExists(atPath: ok.rollback.path), "The rollback copy is removed after the hand-over")
        assertTrue(!fm.fileExists(atPath: ok.helper.path), "The helper removes its own folder")

        // 2. The new build did not start: the old copy asks for its bundle back.
        let back = start("restore")
        assertTrue(waitUntil(30) { UpdateManager.helperStatus(in: back.helper) == "swapped" }, "The second swap lands")
        UpdateManager.requestRestore(in: back.helper)
        assertTrue(waitUntil(10) { UpdateManager.helperStatus(in: back.helper) == "restored" }, "The helper reports the rollback")
        assertEqual(marker(of: back.app), "old", "The old bundle is back in place")
        assertTrue(!fm.fileExists(atPath: back.rollback.path), "Nothing is left beside it")
        assertTrue(back.runningApp.isRunning, "The old copy keeps running through a rollback")
        assertTrue(waitUntil(5) { !back.script.isRunning }, "The helper exits after a rollback")
        back.runningApp.terminate()

        // 3. The copy fails: nothing changes and the old copy is told so.
        let broken = start("broken", stageNewBuild: false)
        assertTrue(waitUntil(30) { UpdateManager.helperStatus(in: broken.helper) != nil }, "The helper reports a failed copy")
        assertEqual(UpdateManager.helperStatus(in: broken.helper), "failed", "A failed copy is reported as such")
        assertEqual(marker(of: broken.app), "old", "A failed copy leaves the installed bundle in place")
        assertTrue(!fm.fileExists(atPath: broken.rollback.path), "A failed copy leaves no rollback behind")
        assertTrue(waitUntil(5) { !broken.script.isRunning }, "The helper exits after a failed copy")
        broken.runningApp.terminate()

        // --- The new copy waits for the old one instead of asking it to quit ---
        let directory = sandbox.appendingPathComponent("locks", isDirectory: true).path
        try? fm.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let bundleIdentifier = "com.lightspot.tests.handover.\(getpid())"
        let lock = directory + "/handover.lock"
        let old = HolderProcess(lockPath: lock, bundleIdentifier: bundleIdentifier, build: "build-A")
        assertTrue(old.waitFor("locked"), "The old copy holds the lock")
        assertEqual(SingleInstanceGuard.claimReplacing(old.pid, bundleIdentifier: bundleIdentifier, lockPath: lock, build: "build-B"),
                    nil, "The new copy waits while the copy it replaces holds the lock")
        usleep(500_000)
        assertTrue(old.process.isRunning, "The old copy was not asked to quit: it quits once the new one has launched")
        old.process.terminate()
        old.process.waitUntilExit()
        let tookOver = SingleInstanceGuard.claimReplacing(old.pid, bundleIdentifier: bundleIdentifier, lockPath: lock, build: "build-B")
        guard case .run(let fd?) = tookOver else {
            assertTrue(false, "The new copy takes the lock once the old one has quit, got \(String(describing: tookOver))"); return
        }
        close(fd)

        // Anyone else holding the lock gets the ordinary take-over.
        let other = HolderProcess(lockPath: lock, bundleIdentifier: bundleIdentifier, build: "build-C")
        assertTrue(other.waitFor("locked"), "An unrelated copy holds the lock")
        let overOther = SingleInstanceGuard.claimReplacing(4_000_000, bundleIdentifier: bundleIdentifier, lockPath: lock, build: "build-B")
        guard case .run(let fd2?) = overOther else {
            assertTrue(false, "An unrelated holder is taken over as usual, got \(String(describing: overOther))"); return
        }
        assertTrue(other.waitFor("quit"), "The unrelated holder was asked to quit")
        other.process.waitUntilExit()
        close(fd2)

        print("✅ Update hand-over passed all tests!\n")
    }

    // MARK: - Test 32: single instance guard

    /// Child process: takes the lock, prints `locked`, then prints `show` / `quit` for
    /// each request a later launch sends (exiting on `quit`). Lives 10 s at most so a
    /// failed test cannot leave it behind.
    @MainActor
    static func runSingleInstanceHolder(lockPath: String, bundleIdentifier: String, build: String) -> Never {
        func say(_ line: String) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }
        guard case .acquired = SingleInstanceGuard.acquireLock(atPath: lockPath, build: build) else {
            say("busy")
            exit(2)
        }
        let listener = SingleInstanceGuard.RequestListener(
            bundleIdentifier: bundleIdentifier,
            onShowPanel: { say("show") },
            onQuit: { say("quit"); exit(0) }
        )
        say("locked")
        RunLoop.main.run(until: Date().addingTimeInterval(10))
        withExtendedLifetime(listener) {}
        exit(3)
    }

    /// This runner again, in one of its child modes (`main`).
    final class HolderProcess {
        let process = Process()
        private let pipe = Pipe()
        private var output = ""

        convenience init(lockPath: String, bundleIdentifier: String, build: String) {
            self.init(arguments: ["--single-instance-holder", lockPath, bundleIdentifier, build])
        }

        init(arguments: [String]) {
            process.executableURL = Bundle.main.executableURL
            process.arguments = arguments
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            try? process.run()
        }

        var pid: pid_t { process.processIdentifier }

        /// Blocks until the child prints `line`; false if it exits first.
        func waitFor(_ line: String) -> Bool {
            while !output.split(separator: "\n").contains(Substring(line)) {
                let data = pipe.fileHandleForReading.availableData
                if data.isEmpty { return false }
                output += String(decoding: data, as: UTF8.self)
            }
            return true
        }
    }

    @MainActor
    static func testSingleInstanceGuard() {
        print("Testing SingleInstanceGuard...")
        let fileManager = FileManager.default
        let directory = NSTemporaryDirectory() + "lightspot-guard-\(getpid())"
        try? fileManager.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(atPath: directory) }

        // 1. Build identity: stable for one file, new once the file is replaced the way
        //    install.sh does (delete, copy), even at the same path with the same bytes.
        let executable = directory + "/Lightspot"
        fileManager.createFile(atPath: executable, contents: Data("build".utf8))
        let identity = SingleInstanceGuard.buildIdentity(executablePath: executable)
        assertEqual(SingleInstanceGuard.buildIdentity(executablePath: executable), identity, "Identity of an unchanged executable is stable")
        try? fileManager.removeItem(atPath: executable)
        fileManager.createFile(atPath: executable, contents: Data("build".utf8))
        assertTrue(SingleInstanceGuard.buildIdentity(executablePath: executable) != identity, "A reinstalled executable has a new identity")

        // 2. The lock excludes a second holder and records who holds it; closing frees it.
        let lockA = directory + "/a.lock"
        guard case .acquired(let fdA) = SingleInstanceGuard.acquireLock(atPath: lockA, build: "build-1") else {
            assertTrue(false, "First acquire takes the lock"); return
        }
        assertEqual(
            SingleInstanceGuard.acquireLock(atPath: lockA, build: "build-2"),
            .held(by: SingleInstanceGuard.Holder(pid: getpid(), build: "build-1")),
            "Second acquire sees the holder's PID and build"
        )
        close(fdA)
        guard case .acquired(let fdA2) = SingleInstanceGuard.acquireLock(atPath: lockA, build: "build-2") else {
            assertTrue(false, "Lock is free again once the holder closes it"); return
        }
        close(fdA2)

        // 3. An unusable lock path must not stop Lightspot from starting.
        assertEqual(SingleInstanceGuard.acquireLock(atPath: "/dev/null/x.lock", build: "b"), .unavailable, "Unopenable lock file")
        assertEqual(
            SingleInstanceGuard.claim(bundleIdentifier: "com.lightspot.tests.none", lockPath: "/dev/null/x.lock", build: "b"),
            .run(lockFD: nil),
            "Unopenable lock file runs unguarded"
        )

        // 4. Show requests right after launch are a start-up race, not a user.
        let launched = Date()
        assertTrue(!SingleInstanceGuard.shouldHonorShowRequest(launchedAt: launched, now: launched.addingTimeInterval(1)), "Show request 1 s after launch is ignored")
        assertTrue(SingleInstanceGuard.shouldHonorShowRequest(launchedAt: launched, now: launched.addingTimeInterval(SingleInstanceGuard.launchGraceInterval)), "Show request after the grace interval is honored")

        // 5. Across processes, through distributed notifications.
        let bundleIdentifier = "com.lightspot.tests.guard.\(getpid())"
        let lockB = directory + "/b.lock"
        let holder = HolderProcess(lockPath: lockB, bundleIdentifier: bundleIdentifier, build: "build-A")
        assertTrue(holder.waitFor("locked"), "Holder process took the lock")
        assertEqual(
            SingleInstanceGuard.acquireLock(atPath: lockB, build: "probe"),
            .held(by: SingleInstanceGuard.Holder(pid: holder.pid, build: "build-A")),
            "Another process's lock is visible with its PID"
        )

        // Same build started again: hand off, the running copy is asked to show its panel.
        assertEqual(
            SingleInstanceGuard.claim(bundleIdentifier: bundleIdentifier, lockPath: lockB, build: "build-A"),
            .handedOff,
            "Second launch of the same build hands off"
        )
        assertTrue(holder.waitFor("show"), "Running copy received the show request")

        // A different build (reinstall / rebuild / update): the old copy quits, the new one runs.
        let takeOver = SingleInstanceGuard.claim(bundleIdentifier: bundleIdentifier, lockPath: lockB, build: "build-B")
        guard case .run(let fdB?) = takeOver else {
            assertTrue(false, "New build takes over, got \(takeOver)"); return
        }
        assertTrue(holder.waitFor("quit"), "Old build received the quit request")
        holder.process.waitUntilExit()
        assertEqual(
            SingleInstanceGuard.acquireLock(atPath: lockB, build: "probe"),
            .held(by: SingleInstanceGuard.Holder(pid: getpid(), build: "build-B")),
            "New build now holds the lock"
        )
        close(fdB)

        // 6. SIGKILL (install.sh's last resort) releases the lock: no stale lock.
        let lockC = directory + "/c.lock"
        let killed = HolderProcess(lockPath: lockC, bundleIdentifier: bundleIdentifier, build: "build-A")
        assertTrue(killed.waitFor("locked"), "Second holder took the lock")
        kill(killed.pid, SIGKILL)
        killed.process.waitUntilExit()
        guard case .acquired(let fdC) = SingleInstanceGuard.acquireLock(atPath: lockC, build: "build-B") else {
            assertTrue(false, "Lock is free once its holder is killed"); return
        }
        close(fdC)

        // 7. A holder that cannot answer (stopped) keeps the lock: the new build gives up.
        let lockD = directory + "/d.lock"
        let stuck = HolderProcess(lockPath: lockD, bundleIdentifier: bundleIdentifier, build: "build-A")
        assertTrue(stuck.waitFor("locked"), "Third holder took the lock")
        kill(stuck.pid, SIGSTOP)
        let gaveUp = SingleInstanceGuard.claim(bundleIdentifier: bundleIdentifier, lockPath: lockD, build: "build-B", takeOverTimeout: 0.5)
        kill(stuck.pid, SIGKILL)
        stuck.process.waitUntilExit()
        assertEqual(gaveUp, .holderDidNotQuit(pid: stuck.pid), "Unresponsive holder: new build exits instead of running twice")

        print("✅ SingleInstanceGuard passed all tests!\n")
    }

    // MARK: - Test 33: HTTP cache and cookies left by URLSession.shared (≤ 1.2.0)

    // MARK: - System Settings opener

    /// LaunchServices' records of System Settings and this user's processes, faked: each PID
    /// recorded or not, alive or dead, with or without windows; a launch adds an instance that
    /// shows its window after `launchDelay`; a clock the waits advance; every open, delivery and
    /// activation logged.
    final class SettingsFake: @unchecked Sendable {
        struct Instance {
            var pid: pid_t
            var alive: Bool
            var windows: Bool
            var recorded = true
            var finished = true
            var readyAt: Date? = nil
        }
        var instances: [Instance] = []
        var now = Date(timeIntervalSince1970: 1_000)
        var opens: [String] = []
        var deliveries: [String] = []
        var activations: [pid_t] = []
        var slept: TimeInterval = 0
        /// The answer to each LaunchServices open in turn; nil (taken) once they run out.
        var answers: [Error?] = []
        /// The answer to each delivery in turn; nil (delivered) once they run out.
        var deliverAnswers: [Error?] = []
        /// Before each sleep: lets a test make an instance exit, or LaunchServices drop it.
        var onSleep: (SettingsFake) -> Void = { _ in }
        /// Runs as each delivery is sent.
        var onDeliver: (SettingsFake, pid_t) -> Void = { _, _ in }
        var launchDelay: TimeInterval = 0.3
        var nextPID: pid_t = 100
        /// The instances this fake launched, LaunchServices' own launches included.
        var launched: [pid_t] = []
        var live: [pid_t] { instances.filter(\.alive).map(\.pid) }
        static let handedToDeadPID = NSError(domain: NSCocoaErrorDomain, code: 256, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -600, userInfo: nil)])

        var environment: SystemSettingsOpener.Environment {
            var env = SystemSettingsOpener.Environment()
            env.instances = { self.instances.filter(\.recorded).map(\.pid) }
            env.liveProcesses = { self.live }
            env.hasWindows = { pid in self.instance(pid)?.windows ?? false }
            env.isFinishedLaunching = { pid in self.instance(pid)?.finished ?? false }
            env.open = { url, mode in
                self.opens.append("\(mode)")
                let answer: Error?
                if !self.answers.isEmpty {
                    answer = self.answers.removeFirst()
                } else if mode == .quiet || mode == .normal, self.instances.contains(where: { $0.recorded && !$0.alive }) {
                    // Measured on 27.2: LaunchServices hands an ordinary open to a dead record,
                    // even beside a live instance.
                    answer = Self.handedToDeadPID
                } else {
                    answer = nil
                }
                if answer == nil { self.launchIfNeeded(mode) }
                return answer
            }
            env.deliver = { url, pid in
                self.deliveries.append("\(pid) \(url.isFileURL ? url.lastPathComponent : url.absoluteString)")
                self.onDeliver(self, pid)
                return self.deliverAnswers.isEmpty ? nil : self.deliverAnswers.removeFirst()
            }
            env.activate = { pid in self.activations.append(pid) }
            env.now = { self.now }
            env.sleep = { seconds in
                self.onSleep(self)
                self.slept += seconds
                self.now = self.now.addingTimeInterval(seconds)
                for index in self.instances.indices where self.instances[index].readyAt.map({ $0 <= self.now }) ?? false {
                    self.instances[index].finished = true
                    self.instances[index].windows = true
                    self.instances[index].readyAt = nil
                }
            }
            return env
        }
        func instance(_ pid: pid_t) -> Instance? { instances.first { $0.pid == pid && $0.alive } }
        /// A new instance always launches; an ordinary open launches only with nothing running,
        /// else LaunchServices hands it to the instance that is.
        func launchIfNeeded(_ mode: SystemSettingsOpener.Mode) {
            guard mode == .newInstance || mode == .newInstancePrompting || live.isEmpty else { return }
            let pid = nextPID
            nextPID += 1
            launched.append(pid)
            instances.append(Instance(pid: pid, alive: true, windows: false, finished: false, readyAt: now.addingTimeInterval(launchDelay)))
        }
        func set(_ pid: pid_t, alive: Bool? = nil, windows: Bool? = nil) {
            guard let index = instances.firstIndex(where: { $0.pid == pid }) else { return }
            if let alive { instances[index].alive = alive }
            if let windows { instances[index].windows = windows }
        }
        func drop(_ pid: pid_t) { instances.removeAll { $0.pid == pid } }
        /// Whoever runs is still running: the opener never quits an instance.
        func stillAlive(_ pids: [pid_t]) -> Bool { pids.allSatisfy { pid in instances.contains { $0.pid == pid && $0.alive } } }
    }

    static func testSystemSettingsOpener() {
        print("Testing SystemSettingsOpener...")
        typealias Opener = SystemSettingsOpener
        let link = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!
        let trackpad = URL(string: "x-apple.systempreferences:com.apple.Trackpad-Settings.extension")!
        let displays = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension")!
        // What 27.2 returns for an open handed to a dead PID, quietly: Cocoa 256 over procNotFound.
        let procNotFound = NSError(domain: NSCocoaErrorDomain, code: 256, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -600, userInfo: ["_LSErrorMessage": "procNotFound"])])
        let otherFailure = NSError(domain: NSCocoaErrorDomain, code: 256, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -10814, userInfo: nil)])
        let wouldNeedConsent = NSError(domain: NSOSStatusErrorDomain, code: -1744)

        // The error it looks for.
        assertTrue(Opener.isHandOffFailure(procNotFound), "procNotFound under Cocoa's 256 is a failed hand-off (measured on 27.2)")
        assertTrue(Opener.isHandOffFailure(NSError(domain: NSOSStatusErrorDomain, code: -600)), "...and bare")
        assertTrue(Opener.isHandOffFailure(NSError(domain: NSOSStatusErrorDomain, code: -609)), "connectionInvalid is one too")
        let deeper = NSError(domain: "x", code: 1, userInfo: [NSUnderlyingErrorKey: procNotFound])
        assertTrue(Opener.isHandOffFailure(deeper), "...looked for down the underlying-error chain")
        assertTrue(!Opener.isHandOffFailure(otherFailure), "Another LaunchServices error is not")
        assertTrue(!Opener.isHandOffFailure(NSError(domain: NSCocoaErrorDomain, code: -600)), "...nor -600 outside OSStatus")

        // What goes through it.
        assertTrue(Opener.opensInSystemSettings(link), "A settings link opens in System Settings")
        assertTrue(Opener.opensInSystemSettings(URL(string: "X-Apple.SystemPreferences:com.apple.Displays-Settings.extension")!), "...whatever the scheme's case")
        assertTrue(Opener.opensInSystemSettings(Opener.appURL), "System Settings itself")
        assertTrue(Opener.opensInSystemSettings(URL(fileURLWithPath: "/System/Applications/System Settings.app/")), "...with a trailing slash")
        assertTrue(Opener.opensInSystemSettings(URL(fileURLWithPath: "/tmp/LightspotMacTweaks.mobileconfig")), "A configuration profile")
        assertTrue(Opener.opensInSystemSettings(URL(fileURLWithPath: "/tmp/Some.prefPane")), "A preference pane")
        assertTrue(!Opener.opensInSystemSettings(URL(string: "https://example.com")!), "A web page does not")
        assertTrue(!Opener.opensInSystemSettings(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")), "...nor another app")
        assertTrue(!Opener.opensInSystemSettings(URL(fileURLWithPath: "/Users/me/Downloads")), "...nor a folder")
        assertTrue(Opener.isSystemSettingsApp(path: "/System/Applications/System Settings.app"), "AppScanner's path for System Settings")
        assertTrue(!Opener.isSystemSettingsApp(path: "/Applications/Settings.app"), "...not another Settings app")

        // Never a quit: the opener has no way to ask an instance to.
        let fields = Mirror(reflecting: Opener.Environment()).children.compactMap(\.label)
        assertTrue(!fields.isEmpty && !fields.contains { $0.lowercased().contains("quit") || $0.lowercased().contains("terminat") },
                   "The opener's system access holds no way to quit an instance (\(fields))")

        // The Apple Event: what LaunchServices itself sends, addressed to the PID.
        if let gurl = Opener.event(for: link, to: 4242) {
            assertEqual(gurl.eventClass, AEEventClass(kInternetEventClass), "A link goes as GURL...")
            assertEqual(gurl.eventID, AEEventID(kAEGetURL), "...GURL")
            let text = gurl.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))
            assertEqual(text?.descriptorType, DescType(typeUTF8Text), "...the link as UTF-8 text (a UTF-16 one reached System Settings as \"x\")")
            assertEqual(text?.data, Data(link.absoluteString.utf8), "...byte for byte")
            let address = gurl.attributeDescriptor(forKeyword: AEKeyword(keyAddressAttr))
            assertEqual(address?.descriptorType, DescType(typeKernelProcessID), "...addressed by PID, past LaunchServices' routing")
            assertEqual(address?.data, withUnsafeBytes(of: pid_t(4242)) { Data($0) }, "...to that PID")
        } else {
            assertTrue(false, "A link makes an event")
        }
        let profile = URL(fileURLWithPath: "/tmp/LightspotMacTweaks.mobileconfig")
        if let odoc = Opener.event(for: profile, to: 4242) {
            assertEqual(odoc.eventClass, AEEventClass(kCoreEventClass), "A file goes as odoc...")
            assertEqual(odoc.eventID, AEEventID(kAEOpenDocuments), "...odoc")
            let files = odoc.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))
            assertEqual(files?.numberOfItems, 1, "...with the one file")
            assertEqual(files?.atIndex(1)?.fileURLValue?.path, profile.path, "...the profile")
        } else {
            assertTrue(false, "A file makes an event")
        }
        assertTrue(Opener.event(for: Opener.appURL, to: 4242) == nil, "System Settings itself needs no event, only activating")
        assertTrue(Opener.sendEvent(Opener.appURL, to: 4242) == nil, "...so nothing is sent for it")

        // Nothing recorded, nothing running: LaunchServices launches it; quietly too.
        let none = SettingsFake()
        assertEqual(Opener.run(link, environment: none.environment), .opened, "Nothing running: opened")
        assertEqual(none.opens, ["quiet"], "...with promptsUserIfNeeded off, once")
        assertEqual(none.launched.count, 1, "...one instance")
        // The list read empty while LaunchServices still held a dead record (measured on 27.2).
        let hidden = SettingsFake()
        hidden.answers = [procNotFound]
        assertEqual(Opener.run(link, environment: hidden.environment), .newInstance, "An empty list hiding a dead record...")
        assertEqual(hidden.opens, ["quiet", "newInstance"], "...ends in one new instance, never an alert")
        assertEqual(hidden.launched.count, 1, "...one")

        // A live instance alone takes it through LaunchServices, which activates it.
        let live = SettingsFake()
        live.instances = [.init(pid: 10, alive: true, windows: true)]
        assertEqual(Opener.run(link, environment: live.environment), .opened, "A running System Settings takes it")
        assertEqual(live.opens, ["quiet"], "...handed over with promptsUserIfNeeded off, once")
        assertTrue(live.deliveries.isEmpty && live.launched.isEmpty && live.slept == 0, "...nothing sent past LaunchServices, nothing launched, no wait")
        // ...unless LaunchServices hands it to a dead record the list didn't show: then straight to it.
        let unseen = SettingsFake()
        unseen.instances = [.init(pid: 10, alive: true, windows: true)]
        unseen.answers = [procNotFound]
        assertEqual(Opener.run(link, environment: unseen.environment), .delivered, "A hand-off failure beside a live instance...")
        assertEqual(unseen.opens, ["quiet"], "...is not retried through LaunchServices")
        assertEqual(unseen.deliveries, ["10 \(link.absoluteString)"], "...the link goes to the live PID")
        assertEqual(unseen.activations, [10], "...which is brought forward")
        assertTrue(unseen.launched.isEmpty && unseen.stillAlive([10]), "...no new instance, and it keeps running")

        // A dead record beside a live instance (LaunchServices picks the dead one, measured):
        // the link goes to the live process by its PID, and nothing through LaunchServices.
        let beside = SettingsFake()
        beside.instances = [.init(pid: 10, alive: false, windows: false), .init(pid: 20, alive: true, windows: true)]
        assertEqual(Opener.run(link, environment: beside.environment), .delivered, "Dead record beside a live one: delivered")
        assertTrue(beside.opens.isEmpty, "...without an open LaunchServices would hand to the dead PID (\(beside.opens))")
        assertEqual(beside.deliveries, ["20 \(link.absoluteString)"], "...to the live PID")
        assertEqual(beside.activations, [20], "...then activated, so System Settings opens the pane it kept pending")
        assertTrue(beside.launched.isEmpty && beside.stillAlive([20]), "...never a new instance, never a quit")
        assertEqual(beside.slept, 0, "...with no wait")
        // Two live ones (the user's own): the newest, the one in front.
        let twoLive = SettingsFake()
        twoLive.instances = [.init(pid: 10, alive: false, windows: false), .init(pid: 20, alive: true, windows: true), .init(pid: 30, alive: true, windows: true)]
        assertEqual(Opener.run(link, environment: twoLive.environment), .delivered, "Two live instances beside a dead record")
        assertEqual(twoLive.deliveries, ["30 \(link.absoluteString)"], "...the newest gets it")
        assertTrue(twoLive.launched.isEmpty && twoLive.stillAlive([20, 30]), "...and both keep running")
        // A file goes the same way; System Settings itself only needs activating.
        let file = SettingsFake()
        file.instances = beside.instances
        assertEqual(Opener.run(profile, environment: file.environment), .delivered, "A profile beside a dead record")
        assertEqual(file.deliveries, ["20 LightspotMacTweaks.mobileconfig"], "...goes to the live PID")
        let app = SettingsFake()
        app.instances = beside.instances
        assertEqual(Opener.run(Opener.appURL, environment: app.environment), .delivered, "System Settings itself beside a dead record")
        assertEqual(app.activations, [20], "...brings the live one forward")
        assertTrue(app.opens.isEmpty && app.launched.isEmpty, "...and launches nothing")

        // The live one doesn't take it (a macOS that wants consent: -1744, never a prompt): it
        // is still brought forward, and nothing else is tried.
        let refused = SettingsFake()
        refused.instances = beside.instances
        refused.deliverAnswers = [wouldNeedConsent]
        assertEqual(Opener.run(link, environment: refused.environment), .undelivered, "A refused delivery")
        assertEqual(refused.activations, [20], "...still brings it forward")
        assertTrue(refused.opens.isEmpty && refused.launched.isEmpty && refused.stillAlive([20]),
                   "...no open to the dead record, no second instance beside the live one, no quit")
        // ...but one that exited as it was sent leaves only dead records: then one new instance.
        let exited = SettingsFake()
        exited.instances = beside.instances
        exited.deliverAnswers = [NSError(domain: NSOSStatusErrorDomain, code: -600)]
        exited.onDeliver = { fake, pid in fake.set(pid, alive: false, windows: false) }
        assertEqual(Opener.run(link, environment: exited.environment), .newInstance, "Gone as the link was sent")
        assertEqual(exited.opens, ["newInstance"], "...one new instance with the link")
        assertEqual(exited.launched.count, 1, "...one")

        // Only dead records (27.2 keeps them seconds to minutes): one new instance, never a
        // hand-off, and the opener waits until it is up, so the next open finds it live.
        let dead = SettingsFake()
        dead.instances = [.init(pid: 10, alive: false, windows: false), .init(pid: 11, alive: false, windows: false)]
        assertEqual(Opener.run(link, environment: dead.environment), .newInstance, "Only dead records: opened in a new instance")
        assertEqual(dead.opens, ["newInstance"], "...straight away, with nothing handed to a dead PID")
        assertEqual(dead.launched.count, 1, "...one instance")
        assertTrue(dead.slept >= dead.launchDelay - 0.01 && dead.slept < dead.launchDelay + 0.2,
                   "...waited for until it showed its window (waited \(dead.slept) s)")
        let deadFails = SettingsFake()
        deadFails.instances = [.init(pid: 10, alive: false, windows: false)]
        deadFails.answers = [otherFailure]
        assertEqual(Opener.run(link, environment: deadFails.environment), .newInstance, "A new instance that fails to launch...")
        assertEqual(deadFails.opens, ["newInstance", "newInstancePrompting"], "...is tried once more, with macOS's own message")
        assertEqual(deadFails.launched.count, 1, "...still one instance")
        let neverLaunches = SettingsFake()
        neverLaunches.instances = [.init(pid: 10, alive: false, windows: false)]
        neverLaunches.answers = [otherFailure, otherFailure]
        assertEqual(Opener.run(link, environment: neverLaunches.environment), .newInstance, "Both launches failing...")
        assertTrue(neverLaunches.launched.isEmpty && neverLaunches.slept == 0, "...wait for nothing")
        let slowLaunch = SettingsFake()
        slowLaunch.instances = [.init(pid: 10, alive: false, windows: false)]
        slowLaunch.launchDelay = 60
        _ = Opener.run(link, environment: slowLaunch.environment)
        assertTrue(slowLaunch.slept >= Opener.launchWait - 0.01 && slowLaunch.slept < Opener.launchWait + 0.2,
                   "A launch that never shows its window is waited for \(Opener.launchWait) s (waited \(slowLaunch.slept) s)")

        // The owner's report: pane after pane with a dead record in the Dock. One new instance,
        // then every later pane goes to it; one System Settings, never quit.
        let panes = SettingsFake()
        panes.instances = [.init(pid: 10, alive: false, windows: false)]
        let env = panes.environment
        assertEqual(Opener.run(link, environment: env), .newInstance, "Pane A past a dead record: a new instance")
        assertEqual(Opener.run(trackpad, environment: env), .delivered, "Pane B: to that instance")
        assertEqual(Opener.run(displays, environment: env), .delivered, "Pane C: to that instance")
        assertEqual(panes.launched, [100], "...one instance launched in all")
        assertEqual(panes.live, [100], "...one running")
        assertEqual(panes.opens, ["newInstance"], "...and only the first open went through LaunchServices")
        assertEqual(panes.deliveries, ["100 \(trackpad.absoluteString)", "100 \(displays.absoluteString)"], "...the others straight to it")
        // ...and once LaunchServices has dropped the dead record, through LaunchServices again.
        panes.drop(10)
        assertEqual(Opener.run(link, environment: env), .opened, "Pane D once the dead record has gone: the ordinary open")
        assertEqual(panes.launched, [100], "...still one instance")
        // With nothing recorded: one launch, then LaunchServices hands the rest to it.
        let fresh = SettingsFake()
        let freshEnv = fresh.environment
        for url in [link, trackpad, displays] { _ = Opener.run(url, environment: freshEnv) }
        assertEqual(fresh.launched.count, 1, "Three panes with nothing running: one instance")
        assertEqual(fresh.opens, ["quiet", "quiet", "quiet"], "...three quiet opens")

        // Half-way instances. Quitting (⌘Q closed its windows): waited for until it exits,
        // never handed the link; then only its dead record is left, so one new instance.
        let quitting = SettingsFake()
        quitting.instances = [.init(pid: 10, alive: true, windows: false)]
        quitting.onSleep = { fake in if fake.slept >= 0.3 { fake.set(10, alive: false) } }
        assertEqual(Opener.run(link, environment: quitting.environment), .newInstance, "Quitting, then gone, record still there")
        assertTrue(quitting.deliveries.isEmpty, "...nothing sent to the instance on its way out")
        assertEqual(quitting.opens, ["newInstance"], "...one new instance")
        assertTrue(quitting.slept >= 0.3 && quitting.slept < 0.3 + quitting.launchDelay + 0.3, "...after waiting for it to exit (waited \(quitting.slept) s)")
        // Launching (no window yet) beside a dead record: waited for, then handed the link,
        // never a second instance beside it.
        let launching = SettingsFake()
        launching.instances = [.init(pid: 10, alive: false, windows: false),
                               .init(pid: 20, alive: true, windows: false, finished: false, readyAt: launching.now.addingTimeInterval(0.4))]
        assertEqual(Opener.run(link, environment: launching.environment), .delivered, "A launching instance beside a dead record")
        assertEqual(launching.deliveries, ["20 \(link.absoluteString)"], "...gets the link once it shows its window")
        assertTrue(launching.launched.isEmpty, "...and no instance beside it")
        // A live one that never shows a window: waited for 5 s, then counted, never a second one.
        let windowless = SettingsFake()
        windowless.instances = [.init(pid: 10, alive: false, windows: false), .init(pid: 20, alive: true, windows: false)]
        assertEqual(Opener.run(link, environment: windowless.environment), .delivered, "A windowless live instance")
        assertTrue(windowless.slept >= Opener.settleWait - 0.01 && windowless.slept < Opener.settleWait + 0.2,
                   "...is waited for \(Opener.settleWait) s (waited \(windowless.slept) s)")
        assertTrue(windowless.launched.isEmpty && windowless.stillAlive([20]), "...then given the link: no second instance, no quit")

        // Another failure is macOS's to report: the ordinary open, at once.
        let other = SettingsFake()
        other.instances = [.init(pid: 10, alive: true, windows: true)]
        other.answers = [otherFailure]
        assertEqual(Opener.run(link, environment: other.environment), .fellBack, "Another error: the fallback")
        assertEqual(other.opens, ["quiet", "normal"], "...the ordinary way")
        assertEqual(other.slept, 0, "...without waiting")
        let otherAlone = SettingsFake()
        otherAlone.answers = [otherFailure]
        assertEqual(Opener.run(link, environment: otherAlone.environment), .fellBack, "With nothing running too")
        assertEqual(otherAlone.opens, ["quiet", "normal"], "...once")

        // One queue, in order: the profile file, then a second later Device Management, even
        // when the first open waits.
        final class Order: @unchecked Sendable {
            let lock = NSLock()
            var urls: [String] = []
            let done = DispatchSemaphore(value: 0)
        }
        let order = Order()
        var slow = SystemSettingsOpener.Environment()
        slow.instances = { [] }
        slow.liveProcesses = { [] }
        slow.open = { url, _ in
            if url.isFileURL { Thread.sleep(forTimeInterval: 0.2) }
            order.lock.lock(); order.urls.append(url.isFileURL ? url.lastPathComponent : url.absoluteString); let count = order.urls.count; order.lock.unlock()
            if count == 2 { order.done.signal() }
            return nil
        }
        Opener.open(URL(fileURLWithPath: "/tmp/LightspotMacTweaks.mobileconfig"), environment: slow)
        Opener.open(URL(string: SettingsProvider.deviceManagementLink)!, environment: slow)
        assertTrue(order.done.wait(timeout: .now() + 5) == .success, "Both opens run")
        assertEqual(order.urls, ["LightspotMacTweaks.mobileconfig", SettingsProvider.deviceManagementLink],
                    "The profile opens before Device Management, though it took longer")
        print("✅ SystemSettingsOpener passed!\n")
    }

    static func testLegacyNetworkStores() {
        print("Testing LegacyNetworkStores...")
        let fm = FileManager.default
        let home = NSTemporaryDirectory() + "lightspot-legacy-\(getpid())"
        let library = home + "/Library"
        try? fm.removeItem(atPath: home)
        try? fm.createDirectory(atPath: home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: home) }
        let id = "com.lightspot.app"
        func make(_ relative: String, directory: Bool = false) {
            let path = library + "/" + relative
            if directory {
                try? fm.createDirectory(atPath: path, withIntermediateDirectories: true)
            } else {
                try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                fm.createFile(atPath: path, contents: Data("x".utf8))
            }
        }
        func exists(_ relative: String) -> Bool { fm.fileExists(atPath: library + "/" + relative) }
        func tree() -> [String] { (fm.subpaths(atPath: home) ?? []).sorted() }

        // 1. Fresh install, no ~/Library at all: nothing is created, not even the folders.
        assertEqual(LegacyNetworkStores.remove(bundleIdentifier: id, libraryPath: library), [],
                    "Nothing to remove on a fresh install")
        assertEqual(tree(), [], "A fresh install gets no Library, Caches or HTTPStorages folder")

        // 2. Fresh install on a lived-in Mac: other apps' stores with the same names stay.
        make("Caches/com.other.app/Cache.db")
        make("Caches/com.lightspot.app.helper/Cache.db")
        make("HTTPStorages/com.other.app/httpstorages.sqlite")
        make("HTTPStorages/com.other.app.binarycookies")
        let lived = tree()
        assertEqual(LegacyNetworkStores.leftovers(bundleIdentifier: id, libraryPath: library), [],
                    "No leftovers without Lightspot's own folders")
        assertEqual(LegacyNetworkStores.remove(bundleIdentifier: id, libraryPath: library), [],
                    "Nothing of other apps is removed")
        assertEqual(tree(), lived, "A fresh install leaves the Library exactly as it was")

        // 3. Upgraded from 1.2.0: exactly what URLSession.shared wrote (measured layout).
        for name in ["Cache.db", "Cache.db-wal", "Cache.db-shm"] { make("Caches/\(id)/\(name)") }
        make("Caches/\(id)/fsCachedData/0A1B2C3D-response-body")
        for name in ["httpstorages.sqlite", "httpstorages.sqlite-wal", "httpstorages.sqlite-shm"] {
            make("HTTPStorages/\(id)/\(name)")
        }
        make("HTTPStorages/\(id).binarycookies")
        let known = LegacyNetworkStores.knownPaths(bundleIdentifier: id, libraryPath: library)
        assertEqual(known.count, 8, "Cache.db + WAL + SHM + bodies, HSTS store + WAL + SHM, cookie jar")
        assertEqual(LegacyNetworkStores.leftovers(bundleIdentifier: id, libraryPath: library), known,
                    "Every known entry is found")
        assertEqual(LegacyNetworkStores.remove(bundleIdentifier: id, libraryPath: library), known,
                    "Every known entry is removed")
        assertTrue(!exists("Caches/\(id)"), "The emptied cache folder goes too")
        assertTrue(!exists("HTTPStorages/\(id)"), "The emptied HTTP storage folder goes too")
        assertTrue(!exists("HTTPStorages/\(id).binarycookies"), "The cookie jar is removed")
        assertEqual(tree(), lived, "Only Lightspot's leftovers went; other apps' stores and the parents stay")

        // 4. Idempotent: the next launch finds nothing and touches nothing.
        assertEqual(LegacyNetworkStores.remove(bundleIdentifier: id, libraryPath: library), [],
                    "A second launch has nothing to do")
        assertEqual(tree(), lived, "A second launch changes nothing")

        // 5. Something unknown in the cache folder is kept, and so is the folder.
        make("Caches/\(id)/Cache.db")
        make("Caches/\(id)/not-from-urlsession.dat")
        assertEqual(LegacyNetworkStores.remove(bundleIdentifier: id, libraryPath: library),
                    [library + "/Caches/\(id)/Cache.db"], "Only the known entry is removed")
        assertTrue(exists("Caches/\(id)/not-from-urlsession.dat") && !exists("Caches/\(id)/Cache.db"),
                   "An unknown file and its folder are kept")
        try? fm.removeItem(atPath: library + "/Caches/\(id)")

        // 6. Cookies only (a version that never cached a response): still removed.
        make("HTTPStorages/\(id).binarycookies")
        assertEqual(LegacyNetworkStores.remove(bundleIdentifier: id, libraryPath: library),
                    [library + "/HTTPStorages/\(id).binarycookies"], "A lone cookie jar is removed")
        assertEqual(tree(), lived, "Back to the lived-in Library")

        // 7. An unusable identifier never resolves to Caches or HTTPStorages themselves.
        make("Caches/Cache.db")
        for bad in ["", ".", "..", "com/lightspot"] {
            assertEqual(LegacyNetworkStores.knownPaths(bundleIdentifier: bad, libraryPath: library), [],
                        "No paths for identifier '\(bad)'")
            assertEqual(LegacyNetworkStores.remove(bundleIdentifier: bad, libraryPath: library), [],
                        "Nothing removed for identifier '\(bad)'")
        }
        assertTrue(exists("Caches/Cache.db"), "A file directly in Caches is never touched")

        print("✅ LegacyNetworkStores passed all tests!\n")
    }

    // MARK: - Test 34: System Settings' own search terms

    static func testSettingsSearchTerms() {
        print("Testing SettingsSearchTerms...")
        let provider = SettingsProvider.shared
        let items = provider.items
        func item(_ deepLinkSuffix: String) -> SettingsItem? {
            items.first { $0.deepLink.hasSuffix(deepLinkSuffix) }
        }

        // The pane list: real pane IDs, and stable IDs for panes macOS renamed.
        assertEqual(Set(items.map(\.id)).count, items.count, "Settings item IDs are unique")
        for settingsItem in items {
            assertTrue(settingsItem.deepLink.hasPrefix(SettingsItem.deepLinkScheme), "\(settingsItem.name) is a System Settings link")
            assertTrue(!settingsItem.extensionID.isEmpty && !settingsItem.extensionID.contains(":") && !settingsItem.extensionID.contains("?"),
                       "\(settingsItem.name) names its extension")
        }
        assertTrue(item(":com.apple.systempreferences.GeneralSettings") != nil, "General opens the General pane")
        assertTrue(item(":com.apple.settings.PrivacySecurity.extension") != nil, "Privacy & Security opens its pane")
        assertTrue(!items.contains { $0.deepLink.contains("General-Settings") || $0.deepLink.contains("Privacy-Settings") },
                   "No link to the pane IDs System Settings does not know")
        assertEqual(item("ControlCenter-Settings.extension")?.id, "settings-control-center", "Menu Bar keeps the Control Center ID")
        assertEqual(item("Siri-Settings.extension")?.id, "settings-siri", "Apple Intelligence & Siri keeps the Siri ID")
        assertEqual(item("Touch-ID-Settings.extension")?.id, "settings-touch-id", "Touch ID & Password keeps the Touch ID ID")
        assertEqual(item("Passwords-Settings.extension")?.id, "settings-passwords", "AutoFill & Passwords keeps the Passwords ID")
        let iCloud = item("AppleIDSettings:icloud")
        assertEqual(iCloud?.extensionID, "com.apple.systempreferences.AppleIDSettings", "iCloud is served by the Apple Account extension")
        assertEqual(iCloud?.termSections, ["iCloud"], "iCloud takes only the iCloud section")
        for (query, pane) in [("family", "Family"), ("vpn", "VPN"), ("icloud", "iCloud"), ("game center", "Game Center"),
                              ("apple pay", "Wallet & Apple Pay"), ("about this mac", "About"), ("login items", "Login Items"),
                              ("language", "Language & Region"), ("profiles", "Device Management")] {
            assertEqual(provider.search(SearchQuery(query)).first?.title, pane, "'\(query)' finds \(pane)")
        }

        assertEqual(SettingsSearchTerms.normalize(" Wi\u{2011}Fi\u{00A0}Help "), "wi-fi help", "Apple's typography folds to typed text")

        // A fake ExtensionKit folder shaped like /System/Library/ExtensionKit/Extensions.
        let fm = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory() + "lightspot-settings-terms-\(getpid())")
        try? fm.removeItem(at: root)
        defer { try? fm.removeItem(at: root) }
        func writePlist(_ object: Any, to url: URL) {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try? PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0)
            fm.createFile(atPath: url.path, contents: data)
        }
        func makePane(_ folder: String, id: String, termsFile: String, point: String = SettingsSearchTerms.settingsExtensionPoint,
                      terms: [String: [String: [(title: String, index: String)]]]) {
            let bundle = root.appendingPathComponent("\(folder).appex/Contents")
            writePlist([
                "CFBundleIdentifier": id,
                "EXAppExtensionAttributes": [
                    "EXExtensionPointIdentifier": point,
                    "SettingsExtensionAttributes": ["searchTermsFileName": termsFile],
                ],
            ], to: bundle.appendingPathComponent("Info.plist"))
            for (language, sections) in terms {
                let plist = sections.mapValues { entries in
                    ["localizableStrings": entries.map { ["title": $0.title, "index": $0.index, "comments": "Localizable index words"] }]
                }
                writePlist(plist, to: bundle.appendingPathComponent("Resources/\(language).lproj/\(termsFile).searchTerms"))
            }
        }
        makePane("DisplaysExt", id: "com.apple.Displays-Settings.extension", termsFile: "DisplaysSearchGroups", terms: [
            "en": ["nightShiftSection": [("Night Shift options", "warm, sunset, night shift")],
                   "ambienceSection": [("True Tone", "white balance")]],
            "vi": ["nightShiftSection": [("Tùy chọn Night Shift", "ấm, hoàng hôn")]],
            "fr": ["nightShiftSection": [("Options de Night Shift", "coucher du soleil")]],
        ])
        makePane("AppleIDSettings", id: "com.apple.systempreferences.AppleIDSettings", termsFile: "appleIDSettingsSearchTerms", terms: [
            "en": ["AppleAccount": [("Apple ID", "two-factor authentication, legacy contact")],
                   "iCloud": [("iCloud", "hide my email, private relay")]],
        ])
        makePane("Wi-Fi", id: "com.apple.wifi-settings-extension", termsFile: "WiFiSettings", terms: [
            "en": ["General_Main": [("Wi\u{2011}Fi", "turn wi\u{2011}fi on, 802.11")]],
        ])
        // Same bundle ID as a real pane, but not a settings extension: never read.
        makePane("SoundIntents", id: "com.apple.Sound-Settings.extension", termsFile: "Sound",
                 point: "com.apple.appintents-extension", terms: ["en": ["Sound": [("Decoy volume", "decoyword")]]])

        func row(_ query: String, _ pane: String) -> SearchResult? {
            provider.search(SearchQuery(query)).first { $0.title == pane }
        }

        assertTrue(provider.loadSearchTerms(from: [root], languages: ["en"]) > 0, "Fixture terms are indexed")
        assertEqual(row("night shift options", "Displays")?.score, 90, "An exact entry title scores 90")
        assertEqual(row("sunset", "Displays")?.subtitle, "System Settings → Displays → Night Shift options",
                    "An index word finds its pane and names the setting")
        assertTrue((row("sunset", "Displays")?.score ?? 100) < 60, "An index word alone never makes a Top Hit")
        assertEqual(row("shift", "Displays")?.subtitle, "System Settings → Displays → Night Shift options", "A later word of a title matches")
        assertEqual(row("white bal", "Displays")?.subtitle, "System Settings → Displays → True Tone", "A prefix of an index phrase matches")
        let display = provider.search(SearchQuery("display")).first
        assertEqual(display?.title, "Displays", "The pane name still leads")
        assertEqual(display?.subtitle, "System Settings → Displays", "A name match keeps the plain subtitle")
        assertEqual(provider.search(SearchQuery("hide my email")).first?.title, "iCloud", "iCloud takes the iCloud section")
        assertEqual(row("legacy contact", "Apple Account")?.subtitle, "System Settings → Apple Account → Apple ID",
                    "Apple Account takes the account section")
        assertTrue(row("legacy contact", "iCloud") == nil, "iCloud does not take the account section")
        assertEqual(row("turn wi-fi", "Wi-Fi")?.subtitle, "System Settings → Wi-Fi → Wi\u{2011}Fi", "A typed hyphen matches U+2011")
        assertTrue(row("decoyword", "Sound") == nil, "An extension of another kind is not read")
        assertTrue(!provider.search(SearchQuery("w")).contains { $0.subtitle.components(separatedBy: " → ").count > 2 },
                   "A single letter does not match System Settings terms")
        assertTrue(row("hoàng hôn", "Displays") == nil, "A language the user does not use is not read")

        // Every preferred language is searched; the earlier one names the setting on a tie.
        provider.loadSearchTerms(from: [root], languages: ["vi-VN", "en"])
        assertEqual(row("hoàng hôn", "Displays")?.subtitle, "System Settings → Displays → Tùy chọn Night Shift",
                    "A Vietnamese term finds the pane")
        assertEqual(row("shift", "Displays")?.subtitle, "System Settings → Displays → Tùy chọn Night Shift", "The first language wins a tie")
        assertTrue(row("coucher", "Displays") == nil, "Only preferred languages are read")
        provider.loadSearchTerms(from: [root], languages: ["en-VN", "vi-VN"])
        assertEqual(row("shift", "Displays")?.subtitle, "System Settings → Displays → Night Shift options", "English first wins the tie back")

        assertEqual(provider.loadSearchTerms(from: [], languages: ["en"]), 0, "No extensions, no terms")
        assertTrue(row("sunset", "Displays") == nil, "Without terms, only names and keywords match")

        print("✅ SettingsSearchTerms passed all tests!\n")
    }

    // MARK: - Test 35: cdm's rules

    /// The rules snapshot build.sh ships in the app, read from the checkout the runner starts in.
    static var bundledCdmRules: URL {
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath + "/Resources/cdm-rules", isDirectory: true)
    }

    static func testCleanDevMacRules() {
        print("Testing CleanDevMac rules...")

        // The snapshot shipped in the app is cdm's own rules folder, and it parses whole.
        guard let bundled = CleanDevMacRules.load(directory: bundledCdmRules, source: .bundled) else {
            print("❌ FAIL: Resources/cdm-rules did not load (run the tests from the repository root)")
            exit(1)
        }
        func rule(_ name: String) -> CleanDevMacRule? { bundled.rules.first { $0.name == name } }
        assertEqual(bundled.source, .bundled, "The snapshot is the bundled source")
        assertEqual(rule("Xcode derived data & device support")?.method, .rm, "Xcode caches are deleted")
        assertEqual(rule("Xcode derived data & device support")?.isDefault, true, "Xcode caches are a safe default")
        assertEqual(rule("Xcode archives")?.isDefault, false, "Archives are opt-in")
        assertEqual(rule("Go module cache")?.method, .rmforce, "The read-only Go module cache is made writable first")
        assertEqual(rule("Empty the Trash")?.method, .emptytrash, "Emptying the Trash keeps its own method")
        let images = rule("Unused Android system images")
        assertEqual(images?.kind, .androidImages, "Android images keep their kind")
        assertTrue(images?.patterns.allSatisfy { $0.contains("system-images") } == true, "Android image candidates come from `images`")
        assertTrue(rule("Browser caches")?.procs.contains("Google Chrome") == true, "A rule's procs are read")
        let idle = rule("Idle AVD image")
        assertEqual(idle?.kind, .androidIdleImages, "Idle AVDs' images keep their kind")
        assertEqual(idle?.idleDays, 60, "...and go by 60 days")
        assertTrue(idle?.patterns.allSatisfy { $0.contains("system-images") } == true, "...from `images`")
        let older = rule("Older Android build-tools & platforms")
        assertEqual(older?.kind, .olderVersions, "Older SDK versions keep their kind")
        assertTrue(older?.patterns.contains("~/Library/Android/sdk/build-tools/*") == true, "...from `candidates`")
        let transcripts = rule("Claude Code transcripts older than 30 days")
        assertEqual(transcripts?.kind, .claudeTranscripts, "Old Claude Code transcripts keep their kind")
        assertEqual(transcripts?.patterns, ["~/.claude/projects/*"], "...from `candidates`")
        assertEqual(transcripts?.idleDays, 30, "...go by 30 days")
        assertEqual(transcripts?.method, .trash, "...go to the Trash")
        assertEqual(transcripts?.isDefault, false, "...and are never ticked")
        let archived = rule("Archived Claude sessions")
        assertEqual(archived?.kind, .claudeArchived, "The sessions archived in Claude desktop keep their kind")
        assertEqual(archived?.patterns, ["~/Library/Application Support/Claude/claude-code-sessions/*/*"], "...from `candidates`")
        assertEqual(archived?.method, .trash, "...go to the Trash")
        assertEqual(archived?.isDefault, false, "...are never ticked")
        assertEqual(archived?.procs, ["Claude"], "...and name the app to quit first")
        assertEqual(rule("PlatformIO platforms & toolchains")?.isDefault, false, "Installed toolchains are opt-in")
        assertTrue(bundled.rules.allSatisfy { $0.patterns.allSatisfy { pattern in
            pattern.hasPrefix("~/") || CleanDevMacEngine.userFolderTokens.contains { pattern.hasPrefix($0.token) }
        } }, "Every bundled pattern is under the home folder or in the user's own temp folders")
        let clones = rule("Leftover Chrome app copies")
        assertEqual(clones?.kind, .codeSignClones, "Chrome's leftover copies keep their kind")
        assertEqual(clones?.patterns, ["@boot-temp/*.code_sign_clone/code_sign_clone.*"], "...from `candidates`, in the user folder's X")
        assertEqual(clones?.isDefault, true, "...and are ticked: nothing comes back for them")
        assertEqual(rule("Clang module cache")?.patterns, ["@cache/clang/ModuleCache"], "Clang's module cache is in the user folder's C")
        assertTrue(rule("Node / npm cache")?.patterns.contains("@temp/node-compile-cache") == true, "Node's compile cache, in its T")
        assertEqual(bundled.terminalOnly, ["Rust toolchain", "Rust offline docs", "Docker / Podman reclaimable data", "Orphaned app data"],
                    "Rust toolchains and their docs, Docker / Podman and orphaned app data are left to cdm in the terminal")
        for name in ["node_modules folders", "Git-ignored files (all repos)", "Docker / Podman reclaimable data", "Orphaned app data",
                     "Rust toolchain", "Rust offline docs"] {
            assertTrue(rule(name) == nil, "'\(name)' is not a cache rule")
        }
        let projects = bundled.projects
        assertEqual(projects.roots, ["~"], "The repo scan starts at the home folder")
        assertEqual(projects.maxDepth, 6, "...goes six levels down")
        assertEqual(projects.maxRepos, 400, "...asks git about at most 400 repos")
        assertEqual(projects.groups, ["~/.gemini/antigravity/brain"], "...and groups an agent's session repos")
        assertTrue(projects.prune.contains("Library") && projects.prune.contains(".npm"), "...never entering Library or tool caches")
        assertEqual(projects.method(forName: "node_modules"), .rm, "node_modules is deleted")
        assertEqual(projects.method(forName: "__pycache__"), .rm, "__pycache__ is deleted")
        assertTrue(projects.method(forName: "src") == nil, "a name the rules do not list is not junk")
        assertEqual(projects.gitignoreMethod, .trash, "other git-ignored files go to the Trash")
        assertTrue(projects.categoryNames.contains("node_modules folders") && projects.categoryNames.contains("Git-ignored files (all repos)"),
                   "The repo scan's categories are named")

        // cdm's defaults for missing fields, and what is left out.
        let file = Data("""
        {"categories": [
          {"icon": "🧪", "name": "No method", "paths": ["~/a"], "default": true},
          {"name": "Unknown method", "method": "shred", "paths": ["~/b"]},
          {"name": "Unknown kind", "kind": "future", "method": "rm", "paths": ["~/c"], "images": ["~/x"]},
          {"name": "Images", "kind": "android-images", "method": "rm", "paths": ["~/everything"], "images": ["~/img/*"]},
          {"name": "No paths", "method": "rm"},
          {"name": "Repo junk", "kind": "project", "method": "rm", "dirs": ["node_modules", "build*"]},
          {"name": "Ignored", "kind": "gitignore", "method": "trash"},
          {"name": "Docker", "kind": "container", "method": "prune", "engines": ["docker"]},
          {"name": "Procs", "method": "trash", "paths": ["~/d"], "procs": ["Code", ""]}
        ]}
        """.utf8)
        let parsed = CleanDevMacRules.parsePatternFile(file)
        assertEqual(parsed?.rules.map(\.name), ["No method", "Unknown kind", "Images", "Procs"], "Only categories cdm would act on are kept")
        assertEqual(parsed?.rules.first?.method, .rm, "A missing method is rm")
        assertEqual(parsed?.rules.first?.isDefault, true, "default is read")
        assertEqual(parsed?.rules.first?.kind, .paths, "A missing kind is paths")
        assertEqual(parsed?.rules[1].kind, .paths, "An unknown kind is read as paths, as cdm reads it")
        assertEqual(parsed?.rules[1].patterns, ["~/c"], "...from `paths`, never another field")
        assertEqual(parsed?.rules[2].patterns, ["~/img/*"], "Android images never fall back to `paths`")
        assertEqual(parsed?.rules[3].method, .trash, "trash is read")
        assertEqual(parsed?.rules[3].procs, ["Code"], "Empty process names are dropped")
        assertEqual(parsed?.terminalOnly, ["Docker"], "A container category is left to cdm")
        assertEqual(parsed?.projects.dirs, [CleanDevMacProjectRules.JunkName(name: "node_modules", method: .rm)],
                    "A project category's names feed the repo scan; a name with a wildcard is dropped, as cdm drops it")
        assertEqual(parsed?.projects.gitignoreMethod, .trash, "A gitignore category turns on the git-ignored pass")
        assertEqual(parsed?.projects.categoryNames, ["Repo junk", "Ignored"], "...and both are named")
        let scanOnly = Data(#"{"scan": {"roots": ["~/code"], "maxDepth": "deep", "maxRepos": 12, "prune": ["vendor"]}}"#.utf8)
        let scanFile = CleanDevMacRules.parsePatternFile(scanOnly)
        assertEqual(scanFile?.projects.roots, ["~/code"], "scan.roots are read")
        assertEqual(scanFile?.maxDepth, 6, "A maxDepth that is not a number falls back to 6, as in cdm")
        assertEqual(scanFile?.maxRepos, 12, "maxRepos is read")
        assertTrue(CleanDevMacRules.parsePatternFile(Data("not json".utf8)) == nil, "A broken file does not parse")

        // The kinds that work out their offer read their globs from a field of their own,
        // and the idle ones need an age.
        let kinds = Data("""
        {"categories": [
          {"name": "Older", "kind": "older-versions", "method": "rm", "paths": ["~/all"], "candidates": ["~/sdk/build-tools/*"]},
          {"name": "Idle", "kind": "android-idle-images", "method": "rm", "idleDays": 60, "paths": ["~/all"], "images": ["~/img/*"]},
          {"name": "Idle, as text", "kind": "android-idle-images", "idleDays": "7", "images": ["~/img/*"]},
          {"name": "Idle, no age", "kind": "android-idle-images", "images": ["~/img/*"]},
          {"name": "Idle, bad age", "kind": "android-idle-images", "idleDays": 6.5, "images": ["~/img/*"]},
          {"name": "Talks", "kind": "claude-transcripts", "method": "rm", "default": true, "idleDays": 30, "candidates": ["~/.claude/projects/*"]},
          {"name": "Talks, no age", "kind": "claude-transcripts", "method": "trash", "idleDays": -1, "candidates": ["~/p/*"]},
          {"name": "Rust", "kind": "rust-toolchains", "method": "rustup", "candidates": ["~/.rustup/toolchains/*"]},
          {"name": "Archived", "kind": "claude-archived", "method": "rm", "default": true, "procs": ["Claude"], "paths": ["~/all"], "candidates": ["~/app/*/*"]},
          {"name": "Archived, a method of its own", "kind": "claude-archived", "method": "sessions", "candidates": ["~/app/*/*"]},
          {"name": "Later", "kind": "some-future-kind", "method": "trash", "candidates": ["~/app/*/*"]}
        ]}
        """.utf8)
        let parsedKinds = CleanDevMacRules.parsePatternFile(kinds)
        assertEqual(parsedKinds?.rules.map(\.name), ["Older", "Idle", "Idle, as text", "Talks", "Archived", "Archived, a method of its own"],
                    "An idle kind without a whole number of days, 0 or more, offers nothing, and nor does an unknown kind with only `candidates`")
        assertEqual(parsedKinds?.rules[0].kind, .olderVersions, "older-versions is read")
        assertEqual(parsedKinds?.rules[0].patterns, ["~/sdk/build-tools/*"], "...from `candidates`, never `paths`")
        assertEqual(parsedKinds?.rules[1].patterns, ["~/img/*"], "android-idle-images is read from `images`")
        assertEqual(parsedKinds?.rules[1].idleDays, 60, "...with its age")
        assertEqual(parsedKinds?.rules[2].idleDays, 7, "An age written as digits is read, as cdm reads it")
        assertEqual(parsedKinds?.rules[3].method, .trash, "Transcripts go to the Trash, whatever the rule says")
        assertEqual(parsedKinds?.rules[3].isDefault, false, "...and are never ticked, whatever the rule says")
        for archived in parsedKinds?.rules.suffix(2) ?? [] {
            assertEqual(archived.kind, .claudeArchived, "claude-archived is read")
            assertEqual(archived.patterns, ["~/app/*/*"], "...from `candidates`, never `paths`")
            assertEqual(archived.method, .trash, "...for the Trash, whatever the rule says")
            assertEqual(archived.isDefault, false, "...and never ticked, whatever the rule says")
        }
        assertEqual(parsedKinds?.rules[4].procs, ["Claude"], "...naming the app to quit")
        assertEqual(parsedKinds?.terminalOnly, ["Rust"], "rust-toolchains is left to cdm, which removes them with rustup")
        assertTrue(parsedKinds?.rules.allSatisfy { $0.patterns != ["~/all"] } == true, "No new kind ever reads `paths`")

        // index.json names files that get joined onto a folder or a URL.
        for name in ["dev-caches.json", "app_caches.json", "rules2.json"] {
            assertTrue(CleanDevMacRules.isSafeFileName(name), "'\(name)' is a rule file name")
        }
        for name in ["../secrets.json", "/etc/x.json", "a/b.json", ".hidden.json", "rules.txt", "x..json", ".json",
                     "ünicode.json", "a b.json", "a%2F.json"] {
            assertTrue(!CleanDevMacRules.isSafeFileName(name), "'\(name)' is refused")
        }
        let index = Data(#"{"patternFiles": ["dev.json", "../escape.json", 7, "app.json"], "orphanConfig": "orphans.json"}"#.utf8)
        assertEqual(CleanDevMacRules.patternFileNames(fromIndex: index), ["dev.json", "app.json"], "Unsafe and non-string names are dropped")
        assertTrue(CleanDevMacRules.patternFileNames(fromIndex: Data("[".utf8)) == nil, "A broken index does not parse")

        // One parsed file at least: a load failure must not look like a clean Mac.
        let dev = Data(#"{"categories": [{"name": "Dev", "method": "rm", "paths": ["~/dev"]}]}"#.utf8)
        let set = CleanDevMacRules.ruleSet(index: index, files: ["dev.json": dev, "app.json": Data("{oops".utf8)], source: .remote)
        assertEqual(set?.rules.map(\.name), ["Dev"], "A broken file is skipped, the rest kept")
        assertEqual(set?.terminalOnly, ["Orphaned app data"], "An orphan config is left to cdm")
        assertTrue(CleanDevMacRules.ruleSet(index: index, files: [:], source: .remote) == nil, "No file at all is a failure")

        // Fetched over HTTPS from GitHub's raw host only, before and after any redirect.
        assertTrue(CleanDevMacRules.isAllowedRemoteURL(CleanDevMacRules.remoteBase.appendingPathComponent("index.json")),
                   "cdm's raw rules are allowed")
        for bad in ["http://raw.githubusercontent.com/x.json", "https://raw.githubusercontent.com.evil.example/x.json",
                    "https://github.com/cleandevmac/cdm", "https://evil.example/raw.githubusercontent.com/x.json"] {
            assertTrue(!CleanDevMacRules.isAllowedRemoteURL(URL(string: bad)!), "\(bad) is refused")
        }
        assertEqual(CleanDevMacRules.localDirectory(home: "/Users/test").path, "/Users/test/.cleandevmac/rules", "cdm's local rules folder")

        print("✅ CleanDevMac rules passed all tests!\n")
    }

    // MARK: - Test 36: cdm's engine — expansion, sizing, the safety gate, deletion

    static func testCleanDevMacEngine() {
        print("Testing CleanDevMac engine...")
        let fm = FileManager.default
        // The home is reached through a symlink, as a relocated home would be, so the
        // lexical and the physical checks of the safety gate see different paths.
        let realHome = NSTemporaryDirectory() + "lightspot-cdm-real-\(getpid())"
        let home = NSTemporaryDirectory() + "lightspot-cdm-home-\(getpid())"
        let outside = NSTemporaryDirectory() + "lightspot-cdm-outside-\(getpid())"
        for path in [home, realHome, outside] { try? fm.removeItem(atPath: path) }
        try? fm.createDirectory(atPath: realHome, withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: outside, withIntermediateDirectories: true)
        try? fm.createSymbolicLink(atPath: home, withDestinationPath: realHome)
        defer {
            CleanDevMacEngine.makeWritable(realHome)
            chmod(outside, 0o755)
            for path in [home, realHome, outside] { try? fm.removeItem(atPath: path) }
        }
        let physicalHome = CleanDevMacEngine.physicalPath(home)
        assertTrue(physicalHome != home && physicalHome.hasSuffix("/lightspot-cdm-real-\(getpid())"), "The home resolves through its symlink")

        @discardableResult
        func make(_ relative: String, bytes: Int = 1) -> String {
            let path = home + "/" + relative
            try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            fm.createFile(atPath: path, contents: Data(repeating: 0x61, count: bytes))
            return path
        }
        @discardableResult
        func write(_ path: String, _ text: String) -> String {
            try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            fm.createFile(atPath: path, contents: Data(text.utf8))
            return path
        }
        @discardableResult
        func mkdir(_ relative: String) -> String {
            let path = home + "/" + relative
            try? fm.createDirectory(atPath: path, withIntermediateDirectories: true)
            return path
        }

        // 1. Paths
        assertEqual(CleanDevMacEngine.expandTilde("~/.npm/_cacache", home: "/Users/a"), "/Users/a/.npm/_cacache", "~/ resolves against home")
        assertEqual(CleanDevMacEngine.expandTilde("~", home: "/Users/a"), "/Users/a", "~ alone is home")
        assertEqual(CleanDevMacEngine.expandTilde("~other/x", home: "/Users/a"), "~other/x", "~user is not expanded")
        assertEqual(CleanDevMacEngine.expandTilde("/abs", home: "/Users/a"), "/abs", "An absolute pattern is kept")
        assertTrue(CleanDevMacEngine.endsWithAny("/sdk/system-images/android-34/x", ["system-images/android-34/x"]), "A suffix after / matches")
        assertTrue(!CleanDevMacEngine.endsWithAny("/sdk/system-images/android-34/x", ["roid-34/x"]), "Part of a component does not")
        assertTrue(!CleanDevMacEngine.endsWithAny("/a", [""]), "An empty entry matches nothing")
        assertTrue(CleanDevMacEngine.isOutOfScope(home + "/Library/Containers/*/Data", home: home), "Sandbox containers are not read")
        assertTrue(CleanDevMacEngine.isOutOfScope(home + "/Library/Group Containers", home: home), "...nor group containers")
        assertTrue(!CleanDevMacEngine.isOutOfScope(home + "/Library/ContainersX/a", home: home), "...and nothing else by prefix")

        make(".cache/vite/deps/chunk.js", bytes: 5000)
        mkdir(".cache/empty")
        make("Library/Application Support/Code/Code Cache/js/0", bytes: 3000)
        make("Library/Application Support/Slack/Code Cache/js/0", bytes: 3000)
        make("Library/Application Support/Slack/.hidden")
        make(".zcompdump-host-5.9")
        make("Library/Containers/com.example.sandboxed/Data/Library/Caches/blob")
        make("Documents/project/build/out.o")
        let matched = CleanDevMacEngine.matchedPaths(patterns: [
            "~/.cache/vite", "~/.cache/empty", "~/.cache/missing",
            "~/Library/Application Support/*/Code Cache", "~/.zcompdump*",
            "~/Library/Containers/*/Data/Library/Caches", "~/Documents/project/build", "~/.cache/vite",
        ], home: home, physicalHome: physicalHome)
        assertEqual(matched, [
            home + "/.cache/vite",
            home + "/Library/Application Support/Code/Code Cache",
            home + "/Library/Application Support/Slack/Code Cache",
            home + "/.zcompdump-host-5.9",
        ], "Existing, non-empty, safe matches in pattern order, once each; empty, missing, sandboxed and protected left out")
        assertEqual(CleanDevMacEngine.expandGlob(home + "/Library/Application Support/Slack/*"),
                    [home + "/Library/Application Support/Slack/Code Cache"], "* never matches a leading dot, as in the shell")

        // 2. Android system images an AVD boots from are never offered.
        let sdk = "Library/Android/sdk/system-images"
        make("\(sdk)/android-34/google_apis/arm64-v8a/system.img", bytes: 100)
        make("\(sdk)/android-33/default/x86_64/system.img", bytes: 100)
        make("\(sdk)/android-35/google_apis_playstore/arm64-v8a/system.img", bytes: 100)
        make("\(sdk)/android-36/default/arm64-v8a/system.img", bytes: 100)
        write(home + "/.android/avd/Pixel_8.avd/config.ini", "hw.cpu.arch=arm64\r\nimage.sysdir.1 = system-images/android-34/google_apis/arm64-v8a/\r\n")
        write(home + "/.android/avd/Tablet.ini", "avd.ini.encoding=UTF-8\npath=\(outside)/Tablet.avd\n")
        write(outside + "/Tablet.avd/config.ini", "image.sysdir.1=system-images/android-35/google_apis_playstore/arm64-v8a/")
        write(outside + "/avdhome/Wear.avd/config.ini", "image.sysdir.1=system-images/android-36/default/arm64-v8a\n")
        let refs = CleanDevMacEngine.avdImageRefs(home: home, environment: ["ANDROID_AVD_HOME": outside + "/avdhome"])
        assertEqual(Set(refs), ["system-images/android-34/google_apis/arm64-v8a", "system-images/android-35/google_apis_playstore/arm64-v8a",
                                "system-images/android-36/default/arm64-v8a"],
                    "Images in use: an AVD's own config, one an .ini points at elsewhere, and one under ANDROID_AVD_HOME")
        assertEqual(CleanDevMacEngine.matchedPaths(patterns: ["~/\(sdk)/*/*/*"], home: home, physicalHome: physicalHome, skip: refs),
                    [home + "/\(sdk)/android-33/default/x86_64"], "Only the image no AVD uses is offered")

        // 2b. An image only idle AVDs boot is offered, naming them (cdm's android-idle-images).
        //     config.ini is written today, as Android Studio rewrites it without booting.
        @discardableResult
        func age(_ path: String, days: Double) -> String {
            try? fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -days * 86_400)], ofItemAtPath: path)
            return path
        }
        let idleAVDs = outside + "/idle-avds"
        func avd(_ name: String, image: String, ranDaysAgo days: Double) {
            let folder = idleAVDs + "/\(name).avd"
            write(folder + "/config.ini", "image.sysdir.1=system-images/\(image)/\n")
            write(idleAVDs + "/\(name).ini", "path=\(folder)\n")
            for file in ["hardware-qemu.ini", "userdata-qemu.img.qcow2"] { age(write(folder + "/" + file, "x"), days: days) }
        }
        make("\(sdk)/android-30/android-tv/arm64-v8a/system.img", bytes: 100)
        make("\(sdk)/android-31/google_apis/arm64-v8a/system.img", bytes: 100)
        avd("atv", image: "android-30/android-tv/arm64-v8a", ranDaysAgo: 81)
        avd("pixel", image: "android-31/google_apis/arm64-v8a", ranDaysAgo: 3)
        let idleEnvironment = ["ANDROID_AVD_HOME": idleAVDs]
        let now = Int(Date().timeIntervalSince1970)
        func idle(_ days: Int) -> [CleanDevMacEngine.IdleImage] {
            CleanDevMacEngine.idleImages(patterns: ["~/\(sdk)/*/*/*"], users: CleanDevMacEngine.avdImageUsers(home: home, environment: idleEnvironment),
                                         days: days, now: now, home: home, physicalHome: physicalHome)
        }
        let atvLast = CleanDevMacEngine.avdLastStarted(idleAVDs + "/atv.avd")
        assertTrue((now - atvLast) / 86_400 == 81, "An AVD last ran when its newest file but config.ini was written")
        assertEqual(idle(60).map(\.path), [home + "/\(sdk)/android-30/android-tv/arm64-v8a"], "Only the image only an idle AVD boots is offered")
        assertEqual(idle(60).first?.avds, ["atv"], "...naming the AVD once, though it is found twice")
        assertEqual(idle(60).first?.lastStarted, atvLast, "...and when it last ran")
        assertEqual(idle(90), [], "At 90 days, an AVD last run 81 days ago is not idle")
        avd("tv2", image: "android-30/android-tv/arm64-v8a", ranDaysAgo: 1)
        assertEqual(idle(60), [], "One recently run AVD keeps the image, however idle the others")
        try? fm.removeItem(atPath: idleAVDs + "/tv2.avd")
        try? fm.removeItem(atPath: idleAVDs + "/tv2.ini")
        avd("tv3", image: "android-30/android-tv/arm64-v8a", ranDaysAgo: 200)
        assertEqual(idle(60).first?.avds, ["atv", "tv3"], "Every idle AVD on the image is named")
        let neverRun = age(write(idleAVDs + "/new.avd/config.ini", "image.sysdir.1=x/\n"), days: 5)
        let configDate = (try? fm.attributesOfItem(atPath: neverRun)[.modificationDate] as? Date)?.map { Int($0.timeIntervalSince1970) }
        assertEqual(CleanDevMacEngine.avdLastStarted(idleAVDs + "/new.avd"), configDate, "An AVD that never ran is as old as its config.ini")
        assertEqual(CleanDevMacEngine.avdLastStarted(home + "/no-such.avd"), 0, "No folder: 0")

        // 2c. All but the newest version of each family (cdm's older-versions).
        func newest(_ names: [String]) -> String? {
            CleanDevMacEngine.newestVersion(names.map { "/x/" + $0 }).map { ($0 as NSString).lastPathComponent }
        }
        assertEqual(newest(["34.0.0", "37.0.0", "36.1.0", "35.0.0", "36.0.0"]), "37.0.0", "The highest build-tools version")
        assertEqual(newest(["9.0.0", "10.0.0"]), "10.0.0", "10 is newer than 9: numbers, not strings")
        assertEqual(newest(["android-35", "android-37.0", "android-36.1"]), "android-37.0", "37.0 above 36.1 above 35")
        assertEqual(newest(["android-36.1", "android-36"]), "android-36.1", "android-36.1 is newer than android-36")
        assertEqual(newest(["36.0.0-rc1", "36.0.0"]), "36.0.0", "A release outranks its own pre-release")
        assertEqual(newest(["36.0.0", "36.0.1-rc1"]), "36.0.1-rc1", "A pre-release of a later version still wins")
        assertEqual(newest(["android-UpsideDownCake", "android-34"]), "android-34", "A codename with no number is oldest")
        assertEqual(newest(["6.9", "07.1"]), "07.1", "A leading zero does not make a field smaller")
        for version in ["34.0.0", "35.0.0", "36.1.0", "37.0.0"] { make("sdk2/build-tools/\(version)/aapt", bytes: 10) }
        for platform in ["android-35", "android-36.1"] { make("sdk2/platforms/\(platform)/android.jar", bytes: 10) }
        make("sdk2/ndk/25.2.9519653/source.properties", bytes: 10)
        mkdir("sdk2/build-tools/38.0.0")
        let olderPaths = CleanDevMacEngine.olderVersionPaths(
            patterns: ["~/sdk2/build-tools/*", "~/sdk2/platforms/*", "~/sdk2/ndk/*", "~/sdk2/build-tools/3*"],
            home: home, physicalHome: physicalHome)
        assertEqual(Set(olderPaths), Set(["build-tools/34.0.0", "build-tools/35.0.0", "build-tools/36.1.0", "platforms/android-35"].map { home + "/sdk2/" + $0 }),
                    "All but the newest of each family; a family of one and an empty folder offer nothing")
        assertEqual(olderPaths.count, Set(olderPaths).count, "A version two patterns reach is offered once")

        // 2d. Old Claude Code sessions (cdm's claude-transcripts): each transcript with its
        //     folder; never a running session, a fresh one, or anything but a session id.
        let project = home + "/.claude/projects/-Users-me-app"
        let oldID = "11111111-1111-4111-8111-111111111111", liveID = "33333333-3333-4333-8333-333333333333"
        age(write(project + "/\(oldID).jsonl", "{}"), days: 45)
        write(project + "/\(oldID)/subagents/agent-a.jsonl", "{}")
        age(write(project + "/\(liveID).jsonl", "{}"), days: 45)
        age(write(project + "/44444444-4444-4444-8444-444444444444.jsonl", "{}"), days: 2)
        age(write(project + "/notes.jsonl", "{}"), days: 45)
        age(write(project + "/memory/MEMORY.md", "note"), days: 45)
        write(home + "/.claude/sessions/4242.json", #"{"pid":4242,"sessionId":"\#(liveID)","kind":"interactive"}"#)
        func transcripts(_ days: Int) -> CleanDevMacEngine.OldTranscripts {
            CleanDevMacEngine.oldTranscripts(patterns: ["~/.claude/projects/*"], days: days, now: now, home: home, physicalHome: physicalHome)
        }
        assertEqual(transcripts(30).paths, [project + "/\(oldID).jsonl", project + "/\(oldID)"],
                    "The old session's transcript and folder; not the running one, the fresh one, notes or memory/")
        assertEqual(transcripts(30).sessions, 1, "One session")
        assertEqual(transcripts(60).sessions, 0, "At 60 days, a 45-day-old session is kept")
        assertEqual(CleanDevMacEngine.runningSessionIDs(claudeFolder: home + "/.claude"), [liveID], "Running sessions are read from sessions/")
        try? fm.removeItem(atPath: home + "/.claude/sessions/4242.json")
        assertEqual(transcripts(30).sessions, 2, "Once its process has gone, the old session is offered too")
        assertTrue(CleanDevMacEngine.isSessionID(oldID) && !CleanDevMacEngine.isSessionID("memory")
                   && !CleanDevMacEngine.isSessionID(String(repeating: "ア", count: 36)), "A session id is a UUID")

        // "Older than 30 days" is what cdm's `find -mtime +30` says: whole days, so 31.
        let ages = outside + "/find-ages"
        for (name, seconds) in [("29d", 29 * 86_400), ("30d1h", 30 * 86_400 + 3_600), ("30d23h", 30 * 86_400 + 82_800), ("31d1m", 31 * 86_400 + 60)] {
            try? fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: TimeInterval(now - seconds))],
                                  ofItemAtPath: write(ages + "/" + name, "x"))
        }
        let byFind = CleanDevMacEngine.output(of: "/usr/bin/find", [ages, "-type", "f", "-mtime", "+30"], timeout: 10)
            .split(separator: "\n").map { URL(fileURLWithPath: String($0)).lastPathComponent }.sorted()
        let byAge = ((try? fm.contentsOfDirectory(atPath: ages)) ?? []).filter { name in
            var info = stat()
            return lstat(ages + "/" + name, &info) == 0 && CleanDevMacEngine.isOlder(mtime: Int(info.st_mtimespec.tv_sec), than: 30, now: now)
        }.sorted()
        assertEqual(byAge, byFind, "Older than 30 days is what find -mtime +30 says")
        assertEqual(byFind, ["31d1m"], "...which is 31 whole days, not 30 and 23 hours")
        assertTrue(!CleanDevMacEngine.isOlder(mtime: now + 3_600, than: 0, now: now), "A file dated in the future is not old")
        let edge = home + "/edge/.claude/projects/-Users-me-app"
        age(write(edge + "/55555555-5555-4555-8555-555555555555.jsonl", "{}"), days: 30.9)
        age(write(edge + "/66666666-6666-4666-8666-666666666666.jsonl", "{}"), days: 31.05)
        assertEqual(CleanDevMacEngine.oldTranscripts(patterns: ["~/edge/.claude/projects/*"], days: 30, now: now, home: home, physicalHome: physicalHome).paths,
                    [edge + "/66666666-6666-4666-8666-666666666666.jsonl"], "A session 30.9 days old waits a few hours more, as cdm's does")

        // 3. The safety gate: cdm's own test cases. Every refused path exists, so a
        //    refusal can only come from the rule under test.
        for folder in CleanDevMacEngine.protectedFolders { mkdir(folder) }
        let cache = mkdir("Library/Caches/com.example.app")
        let blob = make("Library/Caches/com.example.app/blob")
        write(outside + "/precious", "keep")
        try? fm.createSymbolicLink(atPath: home + "/escape-hatch", withDestinationPath: outside)
        try? fm.createSymbolicLink(atPath: outside + "/into-home", withDestinationPath: home + "/Library/Caches")
        func safe(_ path: String) -> Bool { CleanDevMacEngine.isSafeTarget(path, home: home, physicalHome: physicalHome) }
        assertTrue(safe(cache), "A cache folder under home is reachable")
        assertTrue(safe(blob), "A file under home is reachable")
        assertTrue(safe(physicalHome + "/Library/Caches/com.example.app") == false, "Lexically outside home, through the resolved path, is refused")
        for (path, why) in [("", "an empty path"), ("/", "root"), (home, "home itself"), (home + "/", "home with a slash"),
                            (physicalHome, "the resolved home"), (physicalHome + "/", "the resolved home with a slash"),
                            ("Library/Caches", "a relative path"), ("./Library/Caches", "a dot-relative path"),
                            (home + "/Library/../../etc", "parent traversal"), (home + "/Library/Caches/../Caches", ".. even when it stays home"),
                            (home + "/Library/Caches/nope-xyzzy", "a missing path"), ("/etc", "a system folder"),
                            (outside, "a folder outside home"), (outside + "/precious", "a file outside home"),
                            (home + "/escape-hatch/precious", "a symlinked component that escapes home"),
                            (outside + "/into-home/com.example.app", "a path outside home that resolves into it")] {
            assertTrue(!safe(path), "Refused: \(why)")
        }
        for folder in CleanDevMacEngine.protectedFolders {
            assertTrue(!safe(home + "/" + folder), "Protected: ~/\(folder)")
            assertTrue(!safe(mkdir(folder + "/child")), "Protected child: ~/\(folder)/child")
        }
        assertTrue(safe(home + "/escape-hatch"), "A symlink in home is itself reachable: only the link is ever removed")

        // 4. Sizing matches du -sk: hard links counted once, symlinks not followed.
        let tree = mkdir("sizing")
        make("sizing/a.bin", bytes: 10_000)
        make("sizing/nested/b.bin", bytes: 200_000)
        try? fm.linkItem(atPath: tree + "/a.bin", toPath: tree + "/nested/hardlink.bin")
        try? fm.createSymbolicLink(atPath: tree + "/to-outside", withDestinationPath: outside)
        /// What one `du -sk` over `paths` prints for each of them; 0 for one it prints nothing for.
        func du(_ paths: [String]) -> [Int] {
            let du = Process()
            du.executableURL = URL(fileURLWithPath: "/usr/bin/du")
            du.arguments = ["-sk"] + paths
            let pipe = Pipe()
            du.standardOutput = pipe
            du.standardError = FileHandle.nullDevice
            try? du.run()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            du.waitUntilExit()
            var printed: [String: Int] = [:]
            for line in output.split(separator: "\n") {
                let fields = line.split(separator: "\t", maxSplits: 1)
                if fields.count == 2, let kb = Int(fields[0]) { printed[String(fields[1])] = kb }
            }
            return paths.map { printed[$0] ?? 0 }
        }
        let duKB = du([tree]).first
        assertTrue((duKB ?? 0) > 200, "du measured the fixture")
        assertEqual(CleanDevMacEngine.allocatedKB(tree), duKB, "Sizes match du -sk")
        assertEqual(CleanDevMacEngine.allocatedKB(home + "/nope"), 0, "A missing path is 0")

        // A row is sized as cdm sizes it, with one du over all its paths: a file hard-linked
        // into two of them counts in the first; once every link has been met du forgets the
        // file, so a folder and then a folder inside it both count it; and a file du has
        // already counted prints nothing.
        make("rows/a/big.bin", bytes: 300_000)
        make("rows/b/own.bin", bytes: 5_000)
        mkdir("rows/c")
        try? fm.linkItem(atPath: home + "/rows/a/big.bin", toPath: home + "/rows/b/big-link.bin")
        try? fm.linkItem(atPath: home + "/rows/a/big.bin", toPath: home + "/rows/c/big-link.bin")
        func row(_ paths: [String]) -> [Int] {
            CleanDevMacEngine.allocatedKB(paths.map { CleanDevMacEngine.usage($0) ?? CleanDevMacEngine.Usage() })
        }
        for order in [["rows/a", "rows/b", "rows/c"], ["rows/b", "rows/a"], ["rows/c", "rows/b", "rows/a"], ["rows", "rows/a"],
                      ["rows/a", "rows/a/big.bin", "rows/b"], ["rows/a/big.bin", "rows/b/big-link.bin"], ["rows/b", "rows/c"]] {
            let paths = order.map { home + "/" + $0 }
            assertEqual(row(paths), du(paths), "A row's sizes are what one du over its paths prints: \(order)")
        }
        let sharedKB = CleanDevMacEngine.allocatedKB(home + "/rows/a/big.bin")
        assertTrue(sharedKB >= 290, "The shared file is measured")
        assertEqual(row([home + "/rows/a", home + "/rows/b"]), [sharedKB, CleanDevMacEngine.allocatedKB(home + "/rows/b") - sharedKB],
                    "The second path leaves out the file the first counted")
        assertEqual(row([home + "/rows/b"]), du([home + "/rows/b"]), "...which a path on its own counts")
        assertTrue(CleanDevMacEngine.usage(home + "/rows", until: .distantPast) == nil,
                   "A walk past its deadline gives up, as cdm's bounded du does")
        assertEqual(CleanDevMacEngine.usage(home + "/rows", oneFileSystem: true).map { CleanDevMacEngine.allocatedKB([$0]) },
                    du([home + "/rows"]), "Staying on one file system changes nothing within one")

        // 5. Deletion, each method, through the gate.
        func delete(_ path: String, _ method: CleanDevMacRule.Method) -> CleanDevMacEngine.DeleteOutcome {
            CleanDevMacEngine.delete(path, method: method, home: home, physicalHome: physicalHome) { url in
                try fm.moveItem(atPath: url.path, toPath: home + "/.Trash/" + url.lastPathComponent)
            }
        }
        let rmTarget = mkdir("Library/Caches/rm-me")
        make("Library/Caches/rm-me/x")
        assertEqual(delete(rmTarget, .rm), .deleted, "rm deletes")
        assertTrue(!fm.fileExists(atPath: rmTarget), "...and the folder is gone")
        assertEqual(delete(rmTarget, .rm), .alreadyGone, "A second pass finds nothing to do")

        // A read-only tree, like Go's module cache.
        let modules = home + "/go/pkg/mod"
        make("go/pkg/mod/example.com/m@v1.0.0/m.go", bytes: 100)
        for file in [modules + "/example.com/m@v1.0.0/m.go"] { chmod(file, 0o444) }
        for dir in [modules + "/example.com/m@v1.0.0", modules + "/example.com", modules] { chmod(dir, 0o555) }
        if case .failed = delete(modules, .rm) {} else { assertTrue(false, "rm cannot delete a read-only tree") }
        assertEqual(delete(modules, .rmforce), .deleted, "rmforce makes it writable, then deletes it")
        assertTrue(!fm.fileExists(atPath: modules), "...all of it")

        mkdir(".Trash")
        let trashTarget = make("Library/Caches/trash-me.log")
        assertEqual(delete(trashTarget, .trash), .trashed, "trash moves to the Trash")
        assertTrue(!fm.fileExists(atPath: trashTarget) && fm.fileExists(atPath: home + "/.Trash/trash-me.log"), "...where it can be restored")

        make(".Trash/old.txt")
        mkdir(".Trash/old folder/sub")
        make(".Trash/.DS_Store")
        assertEqual(delete(home + "/.Trash", .emptytrash), .deleted, "The Trash is emptied")
        assertEqual((try? fm.contentsOfDirectory(atPath: home + "/.Trash")) ?? ["?"], [], "...of everything, hidden files too")
        assertTrue(fm.fileExists(atPath: home + "/.Trash"), "...and the Trash itself stays")
        let notTrash = mkdir("Library/Caches/not-the-trash")
        make("Library/Caches/not-the-trash/keep")
        assertEqual(delete(notTrash, .emptytrash), .unsafe, "emptytrash empties the Trash and nothing else")
        assertTrue(fm.fileExists(atPath: notTrash + "/keep"), "...whatever path its rule names")

        let protectedFile = make("Documents/keep.txt")
        assertEqual(delete(protectedFile, .rm), .unsafe, "The gate refuses a protected file")
        assertTrue(fm.fileExists(atPath: protectedFile), "...which stays")
        assertEqual(delete(home + "/escape-hatch/precious", .rmforce), .unsafe, "...and a path that leaves home through a symlink")
        assertTrue(fm.fileExists(atPath: outside + "/precious"), "...whose target stays")

        // A symlink is removed, never followed: rmforce must not chmod its target either.
        chmod(outside, 0o555)
        try? fm.createSymbolicLink(atPath: home + "/Library/Caches/link-out", withDestinationPath: outside)
        assertEqual(delete(home + "/Library/Caches/link-out", .rmforce), .deleted, "A symlink is deleted")
        var outsideInfo = stat()
        stat(outside, &outsideInfo)
        assertEqual(outsideInfo.st_mode & 0o777, 0o555, "...without making its target writable")
        assertTrue(fm.fileExists(atPath: outside + "/precious"), "...or touching what it points at")
        chmod(outside, 0o755)

        // 6. Formatting, as cdm prints it.
        assertEqual(CleanDevMacEngine.humanKB(0), "0 KB", "Zero")
        assertEqual(CleanDevMacEngine.humanKB(1023), "1023 KB", "Under a MiB stays in KB")
        assertEqual(CleanDevMacEngine.humanKB(1024), "1 MB", "A MiB")
        assertEqual(CleanDevMacEngine.humanKB(1536), "2 MB", "Whole MB, rounded as cdm's awk rounds")
        assertEqual(CleanDevMacEngine.humanKB(1_048_576), "1.00 GB", "A GiB with two decimals")
        assertEqual(CleanDevMacEngine.humanKB(239_356_416), "228.27 GB", "A disk's worth")
        let disk = CleanDevMacEngine.DiskStats(totalKB: 239_356_416, freeKB: 69_782_323)
        assertEqual(disk.usedPercent, 71, "Used share, rounded")
        assertEqual(disk.line, "228.27 GB total · 161.72 GB used (71%) · 66.55 GB free", "cdm's disk line")
        let live = CleanDevMacEngine.diskStats(path: home)
        assertTrue((live?.totalKB ?? 0) > 0 && (live?.freeKB ?? -1) >= 0 && (live?.freeKB ?? 0) <= (live?.totalKB ?? 0), "The home volume is measured")
        assertEqual(CleanDevMacEngine.displayPath(home + "/Library/Caches", home: home), "~/Library/Caches", "home shows as ~")
        assertEqual(CleanDevMacEngine.displayPath(home, home: home), "~", "home itself is ~")
        assertEqual(CleanDevMacEngine.displayPath(home + "-other/x", home: home), home + "-other/x", "A sibling of home is not ~")

        // 7. The clean log, shared with cdm and capped like cdm caps it.
        assertTrue(CleanDevMacEngine.rotatedLog(Data("one\ntwo\n".utf8), now: Date()) == nil, "Under the cap the log is kept whole")
        var big = Data()
        var line = 0
        while big.count <= CleanDevMacEngine.logMaxBytes {
            big.append(contentsOf: "entry \(line) \(String(repeating: "x", count: line % 90))\n".utf8)
            line += 1
        }
        let rotated = CleanDevMacEngine.rotatedLog(big, now: Date()) ?? Data()
        let rotatedLines = String(decoding: rotated, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        assertTrue(rotatedLines.count > 3 && rotatedLines[1].hasPrefix("Truncated "), "A rotated log says so at the top")
        assertTrue(rotated.count <= CleanDevMacEngine.logKeepBytes + 200, "...and keeps the newest 256 KiB")
        assertTrue(rotatedLines[3].hasPrefix("entry "), "...starting on a whole line")
        assertTrue(rotated.suffix(2000) == big.suffix(2000), "...through the very end")
        let logURL = CleanDevMacEngine.logURL(home: home)
        CleanDevMacEngine.appendToLog("first\n", url: logURL)
        assertEqual(CleanDevMacEngine.append(Data("second\n".utf8), to: logURL), Data(), "A log takes all it is given")
        assertEqual(try? String(contentsOfFile: home + "/.cleandevmac/clean.log", encoding: .utf8), "first\nsecond\n", "Runs are appended to ~/.cleandevmac/clean.log")
        assertEqual(CleanDevMacEngine.append(Data("third".utf8), to: logURL.appendingPathComponent("log")), Data("third".utf8),
                    "...and what can't be written is given back")

        // 8. Running apps, by the names a rule's procs use.
        let me = String(URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent.prefix(31))
        let runningNames = CleanDevMacEngine.runningProcessNames()
        assertTrue(runningNames.contains(me), "The process list includes this runner")
        if getuid() != 0 {
            assertTrue(!runningNames.contains("launchd"), "...and only this account's processes: not launchd, pid 1, root's (cdm's pgrep -U \"$UID\")")
        }

        // 9. What a restart would free: cdm's test_restart.sh cases.
        typealias Volume = CleanDevMacEngine.Volume
        let data = Volume(device: "/dev/disk3s5", mountPoint: "/System/Volumes/Data", usedKB: 201_326_592)
        let vm = Volume(device: "/dev/disk3s6", mountPoint: "/System/Volumes/VM", usedKB: 14_680_064)
        assertEqual(CleanDevMacEngine.swapKB(home: data, vm: vm), 14_680_064, "Swap is the VM volume's Used column, in KiB")
        assertEqual(CleanDevMacEngine.swapKB(home: Volume(device: "/dev/disk5s1", mountPoint: "/Volumes/Work", usedKB: 1), vm: vm), 0,
                    "A VM volume in another container is not this disk's swap")
        assertEqual(CleanDevMacEngine.swapKB(home: Volume(device: "/dev/disk12s5", mountPoint: "/System/Volumes/Data", usedKB: 1),
                                             vm: Volume(device: "/dev/disk1s6", mountPoint: "/System/Volumes/VM", usedKB: 14_680_064)), 0,
                    "disk12s5 and disk1s6 are different containers")
        assertEqual(CleanDevMacEngine.swapKB(home: data, vm: Volume(device: "/dev/disk3s1s1", mountPoint: "/", usedKB: 12_582_912)), 0,
                    "A volume mounted anywhere else is not swap")
        assertEqual(CleanDevMacEngine.swapKB(home: data, vm: nil), 0, "No VM volume, no swap")
        assertEqual(CleanDevMacEngine.swapKB(home: Volume(device: "map auto_home", mountPoint: "/System/Volumes/Data/home", usedKB: 0), vm: vm), 0,
                    "A home that is not on a disk has no swap of its own")
        assertEqual(CleanDevMacEngine.swapKB(home: Volume(device: "devfs", mountPoint: "/dev", usedKB: 0),
                                             vm: Volume(device: "devfs", mountPoint: "/System/Volumes/VM", usedKB: 5)), 0,
                    "...even when the VM row names the same thing")
        assertEqual(CleanDevMacEngine.container(of: "/dev/disk3s1s1"), "/dev/disk3", "A snapshot's device is in its disk's container")
        assertEqual(CleanDevMacEngine.container(of: "/dev/disk12s1"), "/dev/disk12", "...and the whole disk number is kept")

        let tempA = make("temp-a/one.bin", bytes: 50_000)
        make("temp-b/deep/two.bin", bytes: 20_000)
        let homeDevice = CleanDevMacEngine.volume(of: home)?.device ?? "?"
        assertTrue(homeDevice.hasPrefix("/dev/"), "The home volume's device is read")
        assertEqual(CleanDevMacEngine.tempKB(homeDevice: homeDevice, folders: [home + "/temp-a", "", home + "/temp-b", home + "/temp-none", tempA]),
                    CleanDevMacEngine.allocatedKB(home + "/temp-a") + CleanDevMacEngine.allocatedKB(home + "/temp-b"),
                    "Both temp folders are summed; a missing one, a file or no folder at all counts 0")
        assertEqual(CleanDevMacEngine.tempKB(homeDevice: "/dev/disk99s9", folders: [home + "/temp-a"]), 0,
                    "A temp folder on another volume is left out")
        let tempFolders = CleanDevMacEngine.bootTempFolders()
        let getconf = CleanDevMacEngine.output(of: "/usr/bin/getconf", ["DARWIN_USER_TEMP_DIR"], timeout: 5)
        assertEqual(tempFolders, [getconf.trimmingCharacters(in: .newlines), "/private/tmp"],
                    "The temp folders a boot empties: getconf's DARWIN_USER_TEMP_DIR, then /private/tmp")

        // lsof -F output in the order the real one prints it: one plist cache shared by two
        // processes; Chrome holding one deleted 3 GiB file on two descriptors, and a deleted
        // folder; node holding a 1 GiB file.
        let lsofFields = """
        p1317
        cloginwindow
        ftxt
        tREG
        D0x1000010
        s72984
        i98761291
        n/Library/Preferences/Logging/.plist-cache.Cj6gIpVn
        p1355
        cdistnoted
        ftxt
        tREG
        D0x1000010
        s72984
        i98761291
        n/Library/Preferences/Logging/.plist-cache.Cj6gIpVn
        p2001
        cGoogle Chrome
        f41
        tREG
        D0x1000010
        s3221225472
        i555
        n/private/var/folders/xx/T/blob
        f42
        tREG
        D0x1000010
        s3221225472
        i555
        n/private/var/folders/xx/T/blob
        f7
        tDIR
        D0x1000010
        s4096
        i556
        n/private/tmp/gone
        p3003
        cnode
        f19
        tREG
        D0x1000010
        s1073741824
        i777
        n/private/tmp/task.output
        """
        let held = CleanDevMacEngine.heldOpen(lsofFields: lsofFields)
        assertEqual(held.kb, 4_194_375, "Each deleted file counts once, folders not at all")
        assertEqual(held.apps, ["Google Chrome", "node", "loginwindow"], "...and the three biggest holders come biggest first")
        assertEqual(CleanDevMacEngine.heldOpen(lsofFields: "").kb, 0, "No deleted files is 0...")
        assertEqual(CleanDevMacEngine.heldOpen(lsofFields: "").apps, [], "...and no holders")
        assertEqual(CleanDevMacEngine.heldOpen(lsofFields: lsofFields.replacingOccurrences(of: "D0x1000010\ns3221225472\ni555\nn/private/var/folders/xx/T/blob\nf42\ntREG\nD0x1000010",
                                                                                        with: "D0x1000010\ns3221225472\ni555\nn/private/var/folders/xx/T/blob\nf42\ntREG\nD0x2000020")).kb,
                    4_194_375 + 3_145_728, "The same inode on another device is another file")

        assertEqual(CleanDevMacEngine.output(of: "/bin/echo", ["hello"], timeout: 5), "hello\n", "A command's output is read whole")
        var started = Date()
        assertEqual(CleanDevMacEngine.output(of: "/bin/sh", ["-c", "echo first; sleep 30"], timeout: 0.5), "first\n",
                    "A command that runs too long is stopped, and what it printed is kept")
        assertTrue(Date().timeIntervalSince(started) < 3, "...within its time")
        started = Date()
        _ = CleanDevMacEngine.output(of: "/bin/sh", ["-c", "(sleep 30) & sleep 30"], timeout: 0.5)
        assertTrue(Date().timeIntervalSince(started) < 3, "Stopping a command stops its process group, and the pipe closes")
        if fm.isExecutableFile(atPath: "/usr/bin/perl") {
            started = Date()
            _ = CleanDevMacEngine.output(of: "/bin/sh", ["-c", "/usr/bin/perl -e 'setpgrp(0, 0); sleep 10' & sleep 30"], timeout: 0.5)
            assertTrue(Date().timeIntervalSince(started) < 4, "A child that left the group and keeps the pipe open is not waited for")
        }
        // df's Used is the volume's own; statfs's free blocks are the whole APFS container's.
        let dfRows = CleanDevMacEngine.output(of: "/bin/df", ["-Pk", "/System/Volumes/VM", home], timeout: 10)
            .split(separator: "\n").map { $0.split(separator: " ", omittingEmptySubsequences: true).map(String.init) }
        for (row, path) in zip(dfRows.dropFirst(), ["/System/Volumes/VM", home]) where row.count >= 6 {
            let dfUsed = Int(row[2]) ?? -1
            let used = CleanDevMacEngine.volume(of: path)?.usedKB ?? -1
            assertTrue(abs(used - dfUsed) <= max(dfUsed / 100, 4096), "Used is df's for \(row.last ?? path): \(used) KB, df \(dfUsed) KB")
        }

        var estimate = CleanDevMacEngine.RestartEstimate(swapKB: 14_680_064, tempKB: 21_076_377, heldKB: 2_202_010, heldApps: ["Google Chrome", "node"])
        assertEqual(estimate.line(freeKB: 445_644),
                    "A restart would free about 36.20 GB: 14.00 GB of swap, 20.10 GB of temp files, 2.10 GB of deleted files still held open by Google Chrome, node — quitting them frees that part now",
                    "The note names every part, and the apps holding deleted files")
        estimate.heldKB = 43_442
        estimate.heldApps = ["linkd", "sharingd", "Google Chrome"]
        assertEqual(estimate.line(freeKB: 445_644),
                    "A restart would free about 34.14 GB: 14.00 GB of swap, 20.10 GB of temp files, 42 MB of deleted files still held open",
                    "A small held part names no apps")
        estimate.heldKB = 524_288
        assertEqual(estimate.line(freeKB: 445_644),
                    "A restart would free about 34.60 GB: 14.00 GB of swap, 20.10 GB of temp files, 512 MB of deleted files still held open",
                    "A held part under 1 GiB names no apps, whatever the note's floor")
        estimate.heldKB = 1_048_576
        assertEqual(estimate.line(freeKB: 445_644),
                    "A restart would free about 35.10 GB: 14.00 GB of swap, 20.10 GB of temp files, 1.00 GB of deleted files still held open by linkd, sharingd, Google Chrome — quitting them frees that part now",
                    "A held part of exactly 1 GiB names its apps")
        assertEqual(CleanDevMacEngine.RestartEstimate(swapKB: 14_680_064, tempKB: 12).line(freeKB: 445_644),
                    "A restart would free about 14.00 GB: 14.00 GB of swap", "Parts under 1 MiB are left out")
        assertEqual(CleanDevMacEngine.RestartEstimate(swapKB: 102_399).line(freeKB: 0), nil, "Quiet below 100 MiB")
        assertTrue(CleanDevMacEngine.RestartEstimate(swapKB: 102_400).line(freeKB: 0) != nil, "...and speaks at exactly 100 MiB")
        assertEqual(CleanDevMacEngine.RestartEstimate(swapKB: 5_242_956).line(freeKB: 5_242_957), nil, "Quiet while the disk has more free")
        assertTrue(CleanDevMacEngine.RestartEstimate(swapKB: 5_242_956).line(freeKB: 5_242_956) != nil, "...and speaks once it matches the free space")
        let thisMac = CleanDevMacEngine.restartEstimate(home: NSHomeDirectory())
        assertTrue(thisMac.swapKB >= 0 && thisMac.tempKB >= 0 && thisMac.heldKB >= 0 && thisMac.heldApps.count <= 3, "This Mac's own estimate is measured")

        // 10. Claude Code's history note: cdm's test_claude_history.sh cases, in a Claude
        //     Code folder of their own (2d's ~/.claude has sessions of its own).
        let claude = home + "/claude-config"
        let projects = claude + "/projects/-Users-me-app"
        func session(_ number: Int) -> String { String(format: "%08d-0000-4000-8000-000000000000", number) }
        for number in 1...3 { age(write(projects + "/\(session(number)).jsonl", "{}\n"), days: 45) }
        write(projects + "/\(session(4)).jsonl", "{}\n")
        age(write(projects + "/\(session(8)).jsonl", "{}\n"), days: 30.9)
        age(write(projects + "/notes.jsonl", "{}\n"), days: 45)
        age(write(projects + "/sub/\(session(5)).jsonl", "{}\n"), days: 45)
        write(projects + "/memory/MEMORY.md", "# memory\n")
        age(write(outside + "/linked-project/\(session(6)).jsonl", "{}\n"), days: 45)
        try? fm.createSymbolicLink(atPath: claude + "/projects/-linked", withDestinationPath: outside + "/linked-project")
        try? fm.createSymbolicLink(atPath: projects + "/\(session(7)).jsonl", withDestinationPath: projects + "/\(session(1)).jsonl")
        let nowSeconds = now
        let history = CleanDevMacEngine.claudeHistory(folder: claude, now: nowSeconds)
        assertEqual(history?.oldTranscripts, 3,
                    "Sessions past 30 days, right inside a project folder: no other name, no deeper file, no link, not one 30.9 days old")
        assertEqual(history?.keepDays, 30, "...against Claude Code's default limit")
        assertEqual(history?.sizeKB, CleanDevMacEngine.allocatedKB(claude + "/projects"), "...with what projects/ holds")
        assertEqual(history?.note(home: home), nil, "Under 1 GiB of history: no note")
        assertEqual(CleanDevMacEngine.claudeHistory(folder: home + "/.claude", now: nowSeconds)?.oldTranscripts, 2,
                    "2d's two old sessions count; its fresh one, notes and memory/ do not")
        let note = CleanDevMacEngine.ClaudeHistory(folder: home + "/.claude", sizeKB: 11_117_312, oldTranscripts: 3, keepDays: 30).note(home: home)
        assertEqual(note?.summary, "10.60 GB of session history in ~/.claude/projects, 3 transcripts older than 30 days.", "The note says how big, how many old")
        assertEqual(note?.advice,
                    "Claude Code keeps Claude Desktop and Cowork sessions at any age; to have it delete them after 30 days too, add \"desktopSessionCleanupPeriodDays\": 30 to ~/.claude/settings.json",
                    "...and the exact setting")
        assertTrue(CleanDevMacEngine.ClaudeHistory(folder: claude, sizeKB: 1_048_576, oldTranscripts: 1, keepDays: 30).note(home: home) != nil, "Exactly 1 GiB: the note")
        assertEqual(CleanDevMacEngine.ClaudeHistory(folder: claude, sizeKB: 1_048_575, oldTranscripts: 1, keepDays: 30).note(home: home), nil, "...and not a KiB less")
        assertEqual(CleanDevMacEngine.ClaudeHistory(folder: claude, sizeKB: 9_999_999, oldTranscripts: 0, keepDays: 30).note(home: home), nil, "No old transcript: no note")

        write(claude + "/settings.json", "{\n  \"theme\": \"dark\",\n  \"cleanupPeriodDays\" : 40\n}\n")
        assertEqual(CleanDevMacEngine.claudeHistory(folder: claude, now: nowSeconds).map { [$0.oldTranscripts, $0.keepDays] }, [3, 40],
                    "cleanupPeriodDays 40: 45-day-old transcripts still count")
        assertTrue(CleanDevMacEngine.ClaudeHistory(folder: claude, sizeKB: 1_048_576, oldTranscripts: 3, keepDays: 40).note(home: home)?.advice
                    .contains("after 40 days too, add \"desktopSessionCleanupPeriodDays\": 40 to") == true, "The advice uses the user's limit")
        write(claude + "/settings.json", "{ \"cleanupPeriodDays\": 50 }\n")
        assertTrue(CleanDevMacEngine.claudeHistory(folder: claude, now: nowSeconds) == nil, "cleanupPeriodDays 50: nothing older, no note")
        write(claude + "/settings.json", "{ \"desktopSessionCleanupPeriodDays\": 30 }\n")
        assertTrue(CleanDevMacEngine.claudeHistory(folder: claude, now: nowSeconds) == nil, "desktopSessionCleanupPeriodDays set: no note")
        try? fm.removeItem(atPath: claude + "/settings.json")
        assertEqual(CleanDevMacEngine.cleanupPeriodDays(settings: "{\"cleanupPeriodDays\": 0}"), nil, "A limit under a day is ignored")
        assertEqual(CleanDevMacEngine.cleanupPeriodDays(settings: "{\"cleanupPeriodDays\":\n 40}"), nil, "...and so is one split across lines, as grep reads it")
        assertEqual(CleanDevMacEngine.cleanupPeriodDays(settings: "{\"cleanupPeriodDays\": 7, \"cleanupPeriodDays\": 9}"), 7, "The first one counts")
        assertEqual(CleanDevMacEngine.cleanupPeriodDays(settings: "{\"cleanupPeriodDays\": \"40\"}"), nil, "A string is not a number of days")
        write(claude + "/settings.json", "{ \"cleanupPeriodDays\": 99999999999999999 }\n")
        assertTrue(CleanDevMacEngine.claudeHistory(folder: claude, now: nowSeconds) == nil, "A limit too long to count in seconds finds nothing older")
        try? fm.removeItem(atPath: claude + "/settings.json")

        assertEqual(CleanDevMacEngine.claudeFolder(home: home, environment: [:]), home + "/.claude", "Claude Code's folder is ~/.claude")
        assertEqual(CleanDevMacEngine.claudeFolder(home: home, environment: ["CLAUDE_CONFIG_DIR": home + "/alt"]), home + "/alt",
                    "...or CLAUDE_CONFIG_DIR")
        assertEqual(CleanDevMacEngine.claudeFolder(home: home, environment: ["CLAUDE_CONFIG_DIR": ""]), home + "/.claude", "...unless it is empty")
        let alt = CleanDevMacEngine.ClaudeHistory(folder: home + "/alt", sizeKB: 1_048_576, oldTranscripts: 1, keepDays: 30).note(home: home)
        assertEqual(alt?.summary, "1.00 GB of session history in ~/alt/projects, 1 transcript older than 30 days.", "CLAUDE_CONFIG_DIR moves the note")
        assertTrue(alt?.advice.hasSuffix("to ~/alt/settings.json") == true, "...and its own settings.json")
        assertTrue(CleanDevMacEngine.claudeHistory(folder: home + "/alt", now: nowSeconds) == nil, "No projects folder: no note")

        print("✅ CleanDevMac engine passed all tests!\n")
    }

    // MARK: - Test 36b: cdm's user folder — its temp folders, the gate's second branch, Chrome's clones

    static func testCleanDevMacUserFolder() {
        print("Testing CleanDevMac user folder & clones...")
        let fm = FileManager.default

        // 1. The real folders: this user's own is accepted; a folder below it, its parent,
        //    the unresolved /var spelling, the home folder and root's folder are not.
        guard let real = CleanDevMacEngine.userFolder() else {
            print("❌ FAIL: this user's /private/var/folders folder was not found")
            exit(1)
        }
        assertTrue(CleanDevMacEngine.isUserFolder(real), "This user's folder has the shape and owner it must")
        assertTrue(!CleanDevMacEngine.isUserFolder(real + "/C"), "A folder below it is not the folder")
        assertTrue(!CleanDevMacEngine.isUserFolder((real as NSString).deletingLastPathComponent), "Its parent is not the folder")
        assertTrue(!CleanDevMacEngine.isUserFolder("/var/folders/" + real.dropFirst("/private/var/folders/".count)),
                   "The unresolved /var spelling is refused")
        assertTrue(!CleanDevMacEngine.isUserFolder(NSHomeDirectory()), "The home folder is not a per-user folder")
        let rootFolder = ((try? fm.contentsOfDirectory(atPath: "/private/var/folders/zz")) ?? []).sorted()
            .map { "/private/var/folders/zz/" + $0 }
            .first { path -> Bool in
                var info = stat()
                return lstat(path, &info) == 0 && info.st_uid == 0 && info.st_mode & S_IFMT == S_IFDIR
            }
        assertTrue(rootFolder != nil, "Premise: root's own folder exists")
        assertTrue(!CleanDevMacEngine.isUserFolder(rootFolder ?? ""), "A folder that is not this user's is refused")

        // 2. A sandbox: a home folder and, outside it, a user folder written resolved, as cdm
        //    resolves USER_FOLDER, so an acceptance can only come from the new branch.
        let base = NSTemporaryDirectory() + "lightspot-cdm-uf-\(getpid())"
        try? fm.removeItem(atPath: base)
        defer { try? fm.removeItem(atPath: base) }
        let home = base + "/home"
        try? fm.createDirectory(atPath: home + "/.Trash", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: base + "/uf/ab/cdef", withIntermediateDirectories: true)
        let physicalHome = CleanDevMacEngine.physicalPath(home)
        let uf = CleanDevMacEngine.physicalPath(base + "/uf/ab/cdef")
        @discardableResult
        func put(_ path: String, bytes: Int = 2) -> String {
            try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            fm.createFile(atPath: path, contents: Data(repeating: 0x78, count: bytes))
            return path
        }
        func expand(_ pattern: String, _ folder: String? = nil) -> String {
            CleanDevMacEngine.expandTilde(pattern, home: home, userFolder: folder)
        }
        assertEqual(expand("@cache/clang/ModuleCache", uf), uf + "/C/clang/ModuleCache", "@cache/ is the folder's C")
        assertEqual(expand("@temp/node-compile-cache", uf), uf + "/T/node-compile-cache", "@temp/ is its T")
        assertEqual(expand("@boot-temp/a.code_sign_clone/b", uf), uf + "/X/a.code_sign_clone/b", "@boot-temp/ is its X")
        assertEqual(expand("~/.npm", uf), home + "/.npm", "~ is still the home folder")
        assertEqual(expand("@cachex/y", uf), "@cachex/y", "A near-miss is no token")
        assertEqual(expand("@cache/clang"), "@cache/clang", "No folder: the token stays as written, a relative path")

        // 3. The gate's second branch: cdm's own test cases. Every refused path exists, so a
        //    refusal can only come from the rule under test.
        put(uf + "/C/clang/ModuleCache/abc.pcm")
        put(uf + "/T/node-compile-cache/v26/x")
        put(uf + "/X/org.x.App.code_sign_clone/code_sign_clone.AbCdEf/App.app.bundle/f")
        put(uf + "/0/com.apple.x/state")
        put(uf + "/Z/other/x")
        put(base + "/outside/precious")
        try? fm.createSymbolicLink(atPath: uf + "/T/link", withDestinationPath: base + "/outside")
        try? fm.createSymbolicLink(atPath: base + "/into-c", withDestinationPath: uf + "/C")
        func safe(_ path: String) -> Bool {
            CleanDevMacEngine.isSafeTarget(path, home: home, physicalHome: physicalHome, userFolder: uf)
        }
        for (path, why) in [(uf + "/C/clang/ModuleCache", "a cache folder in C"), (uf + "/C/clang/ModuleCache/abc.pcm", "a file in C"),
                            (uf + "/T/node-compile-cache", "a folder in T"),
                            (uf + "/X/org.x.App.code_sign_clone/code_sign_clone.AbCdEf", "a clone in X"),
                            (uf + "/T/link", "a symlink in T, itself")] {
            assertTrue(safe(path), "Reachable: \(why)")
        }
        for (path, why) in [(uf, "the folder itself"), (uf + "/C", "C itself"), (uf + "/C/", "C/ with a slash"),
                            (uf + "/C/.", "C/., which is C"), (uf + "/C/./clang", "a ./ segment"),
                            (uf + "/0/com.apple.x", "its 0, which is not a temp folder"), (uf + "/Z/other", "any other folder in it"),
                            (uf + "/C/clang/../clang", "a .. segment"), (uf + "/C/nope", "a missing path"),
                            (uf + "/T/link/precious", "a symlinked component that escapes T"),
                            (base + "/into-c/clang", "a path outside that resolves into C")] {
            assertTrue(!safe(path), "Refused: \(why)")
        }
        assertTrue(!CleanDevMacEngine.isSafeTarget(uf + "/C/clang/ModuleCache", home: home, physicalHome: physicalHome),
                   "No folder: nothing in it is reachable")
        assertEqual(CleanDevMacEngine.delete(uf + "/0/com.apple.x", method: .rm, home: home, physicalHome: physicalHome, userFolder: uf),
                    .unsafe, "Outside C, T and X a delete is refused")
        assertTrue(fm.fileExists(atPath: uf + "/0/com.apple.x/state"), "...and nothing is removed")
        assertEqual(CleanDevMacEngine.matchedPaths(patterns: ["@cache/clang/ModuleCache", "@temp/node-compile-cache"], home: home,
                                                   physicalHome: physicalHome, userFolder: uf),
                    [uf + "/C/clang/ModuleCache", uf + "/T/node-compile-cache"], "Token patterns match in the user folder")
        assertEqual(CleanDevMacEngine.matchedPaths(patterns: ["@cache/clang/ModuleCache"], home: home, physicalHome: physicalHome), [],
                    "No folder: a token pattern matches nothing")
        assertEqual(CleanDevMacEngine.delete(uf + "/C/clang/ModuleCache", method: .rm, home: home, physicalHome: physicalHome,
                                             userFolder: uf), .deleted, "A folder in C is deleted through the gate")

        // 4. Chrome's clones, as cdm's test_code_sign_clones: Fakium has run for 6000 s, its
        //    version 2.0 is installed and 1.0 is gone. Birth times are set as creation dates.
        let now = Int(Date().timeIntervalSince1970)
        let cl = uf + "/X/org.fakium.Fakium.code_sign_clone"
        func clone(_ suffix: String, _ version: String, age: Int) {
            let copy = cl + "/code_sign_clone." + suffix
            let versioned = copy + "/Fakium.app.bundle/Contents/Frameworks/Fakium Framework.framework/Versions/" + version
            // Big enough that the blocks a removed version holds never round to nothing.
            put(versioned + "/Resources/resources.pak", bytes: 65_536)
            put(copy + "/Fakium.app.bundle/Contents/MacOS/Fakium")
            try? fm.setAttributes([.creationDate: Date(timeIntervalSince1970: TimeInterval(now - age))], ofItemAtPath: copy)
        }
        try? fm.createDirectory(atPath: home + "/Applications/Fakium.app/Contents/Frameworks/Fakium Framework.framework/Versions/2.0",
                                withIntermediateDirectories: true)
        clone("aaaaaa", "2.0", age: 5_998)    // born 2 s after the running Fakium started: its copy
        clone("bbbbbb", "2.0", age: 7_200)    // from an earlier launch
        clone("cccccc", "2.0", age: 172_800)  // two days old
        clone("dddddd", "1.0", age: 90_000)   // a version no longer installed
        clone("eeeeee", "1.0", age: 95_000)
        clone("ffffff", "2.0", age: 60)       // a launch still in progress
        put(cl + "/code_sign_clone.hhhhhh/stray")
        try? fm.setAttributes([.creationDate: Date(timeIntervalSince1970: TimeInterval(now - 7_200))], ofItemAtPath: cl + "/code_sign_clone.hhhhhh")
        var born = stat()
        lstat(cl + "/code_sign_clone.dddddd", &born)
        assertEqual(Int(born.st_birthtimespec.tv_sec), now - 90_000, "Premise: a clone's birth time can be set")
        assertEqual(CleanDevMacEngine.entryCount(cl + "/code_sign_clone.bbbbbb"), 11, "A Fakium copy has 11 entries, as find counts them")
        let running = [CleanDevMacEngine.AppProcess(app: "Fakium", started: now - 6_000),
                       CleanDevMacEngine.AppProcess(app: "Other", started: now - 93_600)]

        assertEqual(CleanDevMacEngine.appName(ofExecutable: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"),
                    "Google Chrome", "A process's app is its bundle name")
        assertEqual(CleanDevMacEngine.appName(ofExecutable: "/A/B b.app/Contents/Frameworks/F.framework/Helpers/B b Helper.app/Contents/MacOS/B b Helper"),
                    "B b Helper", "...a helper is an app of its own")
        assertEqual(CleanDevMacEngine.appName(ofExecutable: "/usr/bin/ssh"), nil, "...and a plain binary is none")
        let live = CleanDevMacEngine.runningAppProcesses()
        assertTrue(!live.isEmpty && live.allSatisfy { !$0.app.isEmpty && $0.started > 0 && $0.started <= now + 1 },
                   "This user's running apps are read, each with its start")
        assertTrue(CleanDevMacEngine.cloneVersionShared(app: "Fakium", version: "2.0", home: home), "An installed version is shared")
        assertTrue(!CleanDevMacEngine.cloneVersionShared(app: "Fakium", version: "1.0", home: home), "...a removed one is not")
        assertTrue(!CleanDevMacEngine.cloneVersionShared(app: "Nopium", version: "2.0", home: home), "...nor an app nobody installed")

        let pattern = ["@boot-temp/*.code_sign_clone/code_sign_clone.*"]
        func clones(_ processes: [CleanDevMacEngine.AppProcess], _ folder: String?) -> CleanDevMacEngine.Clones {
            CleanDevMacEngine.codeSignClones(patterns: pattern, processes: processes, now: now, home: home,
                                             physicalHome: physicalHome, userFolder: folder)
        }
        let found = clones(running, uf)
        assertEqual(found.paths, ["bbbbbb", "cccccc", "dddddd", "eeeeee", "hhhhhh"].map { cl + "/code_sign_clone." + $0 },
                    "Offered: every leftover copy; kept: the running app's and a launch in progress")
        // Two 2.0 copies and two 1.0 copies hold 22/3 KiB of metadata a version; only 1.0's
        // blocks, once, are held by its copies alone; the stray copy's 2 entries round to 0.
        let want = 2 * 11 / 3 + 2 * 11 / 3 + CleanDevMacEngine.allocatedKB(cl + "/code_sign_clone.dddddd")
        assertEqual(found.sizes.reduce(0, +), want, "Sized by what the copies alone hold, not by du")
        assertTrue(want < CleanDevMacEngine.allocatedKB(cl), "...which du would count again for every copy")
        assertEqual(clones([], uf).paths, [], "No process list: nothing offered")
        assertEqual(clones(running, nil).paths, [], "No user folder: nothing offered")

        // 5. Through the provider: the row comes sized, and its clean writes one line.
        let provider = CleanDevMacProvider(environment: CleanDevMacProvider.Environment(
            home: home,
            bundledRules: bundledCdmRules,
            processEnvironment: [:],
            fetchRemoteRules: { $0(nil) },
            moveToTrash: { url in try FileManager.default.moveItem(atPath: url.path, toPath: home + "/.Trash/" + url.lastPathComponent) },
            userFolder: uf,
            appProcesses: { running }
        ))
        let rules = CleanDevMacRuleSet(rules: [
            CleanDevMacRule(kind: .codeSignClones, icon: "👥", name: "Copies", desc: "D.", method: .rm, isDefault: true,
                            patterns: pattern, procs: []),
        ], terminalOnly: [], source: .bundled)
        let scan = provider.scanEntries(rules, now: Date(timeIntervalSince1970: TimeInterval(now)))
        assertEqual(scan.entries.map(\.rule.name), ["Copies"], "The clone row is found")
        assertEqual(scan.entries.first?.rule.desc, "5 copies. D.", "...says how many copies it holds")
        assertEqual(scan.entries.first?.sizes, found.sizes, "...and comes sized rather than measured")
        let receipt = provider.performClean(scan.entries)
        assertEqual(((try? fm.contentsOfDirectory(atPath: cl)) ?? []).sorted(), ["code_sign_clone.aaaaaa", "code_sign_clone.ffffff"],
                    "The leftovers are gone; the running app's copy and the new one stay")
        assertEqual(receipt.removedCount, 5, "Five copies removed")
        let log = (try? String(contentsOfFile: home + "/.cleandevmac/clean.log", encoding: .utf8)) ?? ""
        assertTrue(log.contains("  deleted: 5 copies\n") && !log.contains("code_sign_clone.bbbbbb"), "One receipt line for the lot")

        // 6. The rule format: a clone rule reads `candidates`, never `paths`, and Rust's offline
        //    docs, which rustup removes, are left to cdm.
        let parsed = CleanDevMacRules.parsePatternFile(Data(#"""
            {"categories": [
              {"kind": "rust-docs", "name": "Docs", "method": "rustup", "candidates": ["~/.rustup/toolchains/*"]},
              {"kind": "code-sign-clones", "name": "Clones", "candidates": ["@boot-temp/*.code_sign_clone/code_sign_clone.*"]},
              {"kind": "code-sign-clones", "name": "Paths only", "paths": ["@boot-temp/*.code_sign_clone/code_sign_clone.*"]}
            ]}
            """#.utf8))
        assertEqual(parsed?.terminalOnly, ["Docs"], "Rust's offline docs are left to cdm")
        assertEqual(parsed?.rules.map(\.name), ["Clones"], "A clone rule reads `candidates`, never `paths`")
        assertEqual(parsed?.rules.first?.kind, .codeSignClones, "...and keeps its kind")

        print("✅ CleanDevMac user folder & clones passed all tests!\n")
    }

    // MARK: - Test 37: cdm in Lightspot — rule sources, scan, clean, search row

    static func testCleanDevMacProvider() {
        print("Testing CleanDevMacProvider...")
        let fm = FileManager.default
        let home = NSTemporaryDirectory() + "lightspot-cdm-provider-\(getpid())"
        try? fm.removeItem(atPath: home)
        try? fm.createDirectory(atPath: home + "/.Trash", withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: home) }
        @discardableResult
        func make(_ relative: String, bytes: Int) -> String {
            let path = home + "/" + relative
            try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            fm.createFile(atPath: path, contents: Data(repeating: 0x61, count: bytes))
            return path
        }
        func environment(remote: CleanDevMacRuleSet?) -> CleanDevMacProvider.Environment {
            CleanDevMacProvider.Environment(
                home: home,
                bundledRules: bundledCdmRules,
                processEnvironment: [:],
                fetchRemoteRules: { completion in completion(remote) },
                moveToTrash: { url in try FileManager.default.moveItem(atPath: url.path, toPath: home + "/.Trash/" + url.lastPathComponent) }
            )
        }
        func rule(_ name: String, _ method: CleanDevMacRule.Method, _ patterns: [String], isDefault: Bool = true, procs: [String] = []) -> CleanDevMacRule {
            CleanDevMacRule(kind: .paths, icon: "🧪", name: name, desc: "", method: method, isDefault: isDefault, patterns: patterns, procs: procs)
        }
        let fixture = CleanDevMacRuleSet(rules: [
            rule("Big", .rm, ["~/big", "~/shared"], procs: ["Xcode"]),
            rule("Small", .trash, ["~/small", "~/shared"], isDefault: false),
            rule("Nothing", .rm, ["~/absent"]),
            rule("Sandboxed", .rm, ["~/Library/Containers/*/Data/Library/Caches"]),
            rule("Trash", .emptytrash, ["~/.Trash", "~/big"], isDefault: false),
        ], terminalOnly: ["node_modules folders"], source: .remote)

        // 1. Where the rules come from: cdm's local folder, else GitHub, else the app's copy.
        func resolve(_ provider: CleanDevMacProvider) -> Result<CleanDevMacRuleSet, CleanDevMacProvider.LoadFailure>? {
            let done = DispatchSemaphore(value: 0)
            let box = ResultBox<Result<CleanDevMacRuleSet, CleanDevMacProvider.LoadFailure>>()
            provider.resolveRules { result in
                box.value = result
                done.signal()
            }
            _ = done.wait(timeout: .now() + 10)
            return box.value
        }
        assertEqual(try? resolve(CleanDevMacProvider(environment: environment(remote: nil)))?.get().source, .bundled,
                    "Offline, the app's own copy is used")
        assertEqual(try? resolve(CleanDevMacProvider(environment: environment(remote: fixture)))?.get(), fixture,
                    "Online, cdm's live rules are used")
        let local = home + "/.cleandevmac/rules"
        try? fm.createDirectory(atPath: local, withIntermediateDirectories: true)
        fm.createFile(atPath: local + "/index.json", contents: Data(#"{"patternFiles": ["mine.json"]}"#.utf8))
        fm.createFile(atPath: local + "/mine.json", contents: Data(#"{"categories": [{"name": "Mine", "paths": ["~/mine"]}]}"#.utf8))
        let localRules = try? resolve(CleanDevMacProvider(environment: environment(remote: fixture)))?.get()
        assertEqual(localRules?.source, .local, "cdm's local rules folder wins over GitHub, as it does for cdm")
        assertEqual(localRules?.rules.map(\.name), ["Mine"], "...and is read whole")
        fm.createFile(atPath: local + "/index.json", contents: Data("{".utf8))
        if case .failure = resolve(CleanDevMacProvider(environment: environment(remote: fixture))) {} else {
            assertTrue(false, "Broken local rules are an error, never a reason to use other rules")
        }
        try? fm.removeItem(atPath: home + "/.cleandevmac/rules")

        // 2. Scanning: biggest first, a shared path counted once, what is left to cdm named.
        let bigPath = make("big/blob", bytes: 400_000)
        let sharedPath = make("shared/blob", bytes: 100_000)
        let smallPath = make("small/blob", bytes: 40_000)
        make(".Trash/old", bytes: 8_000)
        make("Library/Containers/com.example/Data/Library/Caches/blob", bytes: 1_000)
        let provider = CleanDevMacProvider(environment: environment(remote: fixture))
        let scan = provider.scanEntries(fixture)
        assertEqual(scan.entries.map(\.rule.name), ["Big", "Small", "Trash"], "Found categories, biggest first; empty ones dropped")
        assertEqual(scan.entries.map(\.id), [0, 1, 4], "An entry keeps its rule's position as its ID")
        assertEqual(scan.terminalOnly, ["node_modules folders", "Sandboxed"], "A rule that only reads sandbox containers is left to cdm")
        assertEqual(scan.entries[2].paths, [home + "/.Trash"], "Emptying the Trash only ever names the Trash")
        assertEqual(scan.entries[0].sizes, [CleanDevMacEngine.allocatedKB(home + "/big"), CleanDevMacEngine.allocatedKB(home + "/shared")],
                    "Each path is measured, aligned with the paths")
        let unique = CleanDevMacProvider.uniqueKB(scan.entries)
        assertEqual(unique, scan.entries.reduce(0) { $0 + $1.sizeKB } - CleanDevMacEngine.allocatedKB(home + "/shared"),
                    "A path two categories share is counted once")
        assertEqual(CleanDevMacProvider.runningApps(for: scan.entries, running: ["Xcode", "Finder"]), ["Xcode"], "Running owners are named")
        assertEqual(CleanDevMacProvider.runningApps(for: scan.entries, running: []), [], "...and only running ones")

        // A row is sized as one du over its paths: a file hard-linked into two of them is
        // counted, and freed, once.
        let linkedBig = make("linked/a/big", bytes: 300_000)
        make("linked/b/own", bytes: 5_000)
        try? fm.linkItem(atPath: linkedBig, toPath: home + "/linked/b/big-link")
        let linkedRow = provider.scanEntries(CleanDevMacRuleSet(rules: [rule("Linked", .rm, ["~/linked/a", "~/linked/b"])],
                                                                terminalOnly: [], source: .remote)).entries.first
        let bigKB = CleanDevMacEngine.allocatedKB(linkedBig)
        assertEqual(linkedRow?.sizes, [CleanDevMacEngine.allocatedKB(home + "/linked/a"), CleanDevMacEngine.allocatedKB(home + "/linked/b") - bigKB],
                    "The hard-linked file counts in the first path only")
        let linkedFreed = linkedRow.map { provider.performClean([$0]).freedKB }
        assertEqual(linkedFreed, linkedRow?.sizeKB, "...and the receipt frees it once")
        assertTrue(!fm.fileExists(atPath: home + "/linked/a") && !fm.fileExists(atPath: home + "/linked/b"), "...having removed both paths")

        // Android images an AVD boots from are left out by the scan itself.
        let imageRules = CleanDevMacRuleSet(rules: [
            CleanDevMacRule(kind: .androidImages, icon: "💿", name: "Images", desc: "", method: .rm, isDefault: false,
                            patterns: ["~/sdk/system-images/*/*/*"], procs: []),
        ], terminalOnly: [], source: .remote)
        make("sdk/system-images/android-34/default/arm64-v8a/system.img", bytes: 4_000)
        make("sdk/system-images/android-33/default/arm64-v8a/system.img", bytes: 4_000)
        try? fm.createDirectory(atPath: home + "/.android/avd/Phone.avd", withIntermediateDirectories: true)
        fm.createFile(atPath: home + "/.android/avd/Phone.avd/config.ini",
                      contents: Data("image.sysdir.1=system-images/android-34/default/arm64-v8a/\n".utf8))
        assertEqual(provider.scanEntries(imageRules).entries.first?.paths, [home + "/sdk/system-images/android-33/default/arm64-v8a"],
                    "Only the image no AVD uses is offered")

        // The kinds that work out their offer: an idle AVD's image (one row per image, IDs
        // from itemIDBase), old Claude Code sessions, and all but the newest version.
        func aged(_ relative: String, days: Double) {
            try? fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -days * 86_400)], ofItemAtPath: home + "/" + relative)
        }
        make("sdk/system-images/android-35/android-tv/arm64-v8a/system.img", bytes: 4_000)
        try? fm.createDirectory(atPath: home + "/.android/avd/TV.avd", withIntermediateDirectories: true)
        fm.createFile(atPath: home + "/.android/avd/TV.avd/config.ini",
                      contents: Data("image.sysdir.1=system-images/android-35/android-tv/arm64-v8a/\n".utf8))
        make(".android/avd/TV.avd/userdata-qemu.img.qcow2", bytes: 100)
        aged(".android/avd/TV.avd/userdata-qemu.img.qcow2", days: 90)
        let session = "11111111-1111-4111-8111-111111111111"
        make(".claude/projects/-Users-me-app/\(session).jsonl", bytes: 2_000)
        aged(".claude/projects/-Users-me-app/\(session).jsonl", days: 40)
        make("sdk2/build-tools/36.0.0/aapt", bytes: 3_000)
        make("sdk2/build-tools/37.0.0/aapt", bytes: 3_000)
        let computed = CleanDevMacRuleSet(rules: [
            CleanDevMacRule(kind: .androidIdleImages, icon: "💿", name: "Idle AVD image", desc: "D.", method: .rm, isDefault: false,
                            patterns: ["~/sdk/system-images/*/*/*"], procs: [], idleDays: 60),
            CleanDevMacRule(kind: .claudeTranscripts, icon: "💬", name: "Old transcripts", desc: "T.", method: .trash, isDefault: false,
                            patterns: ["~/.claude/projects/*"], procs: [], idleDays: 30),
            CleanDevMacRule(kind: .olderVersions, icon: "🤖", name: "Older build-tools", desc: "", method: .rm, isDefault: false,
                            patterns: ["~/sdk2/build-tools/*"], procs: []),
        ], terminalOnly: [], source: .remote)
        let computedScan = provider.scanEntries(computed).entries
        func entry(_ name: String) -> CleanDevMacProvider.Entry? { computedScan.first { $0.rule.name == name } }
        let tvRow = entry("Idle AVD image: android-35/android-tv/arm64-v8a")
        assertEqual(tvRow?.id, CleanDevMacProvider.itemIDBase, "An idle image is its own row, numbered from itemIDBase")
        assertEqual(tvRow?.paths, [home + "/sdk/system-images/android-35/android-tv/arm64-v8a"], "...deleting that image only")
        assertTrue(tvRow?.rule.desc.hasPrefix("Booted only by TV, last started ") == true, "...naming the AVD it would stop booting")
        assertTrue(tvRow?.rule.desc.hasSuffix("D. Reinstall: sdkmanager \"system-images;android-35;android-tv;arm64-v8a\"") == true,
                   "...and the package to reinstall")
        assertTrue(computedScan.allSatisfy { !$0.paths.contains(home + "/sdk/system-images/android-34/default/arm64-v8a") },
                   "An image a recently used AVD boots is never offered")
        let talkRow = entry("Old transcripts")
        assertEqual(talkRow?.paths, [home + "/.claude/projects/-Users-me-app/\(session).jsonl"], "The old session's transcript")
        assertEqual(talkRow?.methods, [.trash], "...goes to the Trash")
        assertEqual(talkRow?.rule.isDefault, false, "...unticked")
        assertEqual(talkRow?.rule.desc, "1 session. T.", "...and its row counts the sessions")
        assertEqual(entry("Older build-tools")?.paths, [home + "/sdk2/build-tools/36.0.0"], "All but the newest version")

        // 3. Cleaning: each method, a shared path removed and counted once, a receipt and a log.
        let receipt = provider.performClean(Array(scan.entries.prefix(2)))
        assertTrue(!fm.fileExists(atPath: bigPath) && !fm.fileExists(atPath: sharedPath), "rm deleted Big's paths")
        assertTrue(!fm.fileExists(atPath: home + "/small") && fm.fileExists(atPath: home + "/.Trash/small"), "trash moved Small to the Trash")
        assertEqual(receipt.removedCount, 3, "big, shared and small; shared only once")
        assertEqual(receipt.freedKB, scan.entries[0].sizeKB + scan.entries[1].sizes[0], "Freed counts the shared path once")
        assertTrue(receipt.movedToTrash, "The receipt says something went to the Trash")
        assertEqual(receipt.problems, [], "Nothing was refused")
        let log = (try? String(contentsOfFile: home + "/.cleandevmac/clean.log", encoding: .utf8)) ?? ""
        for expected in ["CleanDevMac run (Lightspot): ", "▸ Big\n  deleted: ~/big\n  deleted: ~/shared\n", "▸ Small\n  trashed: ~/small\n", "Finished: "] {
            assertTrue(log.contains(expected), "The log records '\(expected)'")
        }
        _ = smallPath
        let refused = provider.performClean([CleanDevMacProvider.Entry(id: 9, rule: fixture.rules[0], paths: ["/etc/hosts"], sizes: [4])])
        assertEqual(refused.problems, ["Skipped (unsafe): /etc/hosts"], "A path outside home is refused at clean time too")
        assertEqual(refused.freedKB, 0, "...and frees nothing")

        // Emptying the Trash comes first, wherever its row stands (cdm's clean_order): after a row
        // that moves things there, it would erase them for good in the run that calls them
        // recoverable.
        try? fm.removeItem(atPath: home + "/.Trash/small")
        make("small/blob", bytes: 40_000)
        assertTrue(fm.fileExists(atPath: home + "/.Trash/old"), "Something is in the Trash before the clean")
        let trashLast = provider.performClean([scan.entries[1], scan.entries[2]])
        assertTrue(!fm.fileExists(atPath: home + "/.Trash/old"), "Emptying the Trash erases what it held before the clean")
        assertTrue(fm.fileExists(atPath: home + "/.Trash/small/blob"), "...and never what the same clean moved there")
        assertTrue(trashLast.movedToTrash && trashLast.problems.isEmpty, "...as the receipt says")
        let trashLog = (try? String(contentsOfFile: home + "/.cleandevmac/clean.log", encoding: .utf8)) ?? ""
        assertTrue(trashLog.contains("▸ Trash\n  Trash emptied.\n▸ Small\n  trashed: ~/small\n"), "...and the log, in the order it happened")
        make(".Trash/old", bytes: 8_000)
        try? fm.removeItem(atPath: home + "/.Trash/small")

        // 4. The state machine behind the overlay: scan, a recent scan stands, clean, rescan.
        make("big/blob", bytes: 400_000)
        make("shared/blob", bytes: 100_000)
        assertTrue(environment(remote: fixture).restartEstimate() == nil, "A test home's provider never measures the whole machine")
        var measuredEnvironment = environment(remote: fixture)
        measuredEnvironment.restartEstimate = { CleanDevMacEngine.RestartEstimate(swapKB: 2_000_000, heldApps: ["node"]) }
        let machine = CleanDevMacProvider(environment: measuredEnvironment)
        func wait(_ phase: CleanDevMacProvider.Phase) -> CleanDevMacProvider.Snapshot {
            let deadline = Date().addingTimeInterval(20)
            while Date() < deadline {
                let snapshot = machine.snapshot
                if snapshot.phase == phase { return snapshot }
                usleep(10_000)
            }
            print("❌ FAIL: the cleaner never reached \(phase); it is at \(machine.snapshot.phase)")
            exit(1)
        }
        assertEqual(machine.snapshot.phase, .idle, "A new provider has not scanned")
        machine.startScan()
        let ready = wait(.ready)
        assertEqual(ready.entries.map(\.rule.name), ["Big", "Small", "Trash"], "The scan finds what is there again")
        assertEqual(ready.source, .remote, "...with the rules it was given")
        assertEqual(ready.generation, 1, "...and counts the scan")
        assertTrue(ready.disk != nil && ready.scannedAt != nil, "...with the disk line and the time")
        assertEqual(ready.restart, CleanDevMacEngine.RestartEstimate(swapKB: 2_000_000, heldApps: ["node"]), "...what a restart would free")
        assertEqual(ready.claudeHistory.map { [$0.oldTranscripts, $0.keepDays] }, [1, 30], "...and Claude Code's history in the home it scans")
        assertEqual(ready.claudeHistory?.folder, home + "/.claude", "...read from ~/.claude")
        machine.startScan()
        assertEqual(machine.snapshot.generation, 1, "A recent scan stands")
        machine.clean([0])
        let finished = wait(.finished)
        assertTrue((finished.receipt?.freedKB ?? 0) > 0 && finished.entries.isEmpty, "Cleaning ends on a receipt")
        assertTrue(!fm.fileExists(atPath: home + "/big"), "...having deleted what was ticked")
        assertTrue(fm.fileExists(atPath: home + "/.Trash/old"), "...and nothing that was not")
        machine.clean([4])
        assertEqual(machine.snapshot.phase, .finished, "A finished scan cannot be cleaned again")
        machine.startScan()
        assertEqual(wait(.ready).generation, 2, "After a clean, opening the cleaner measures again")

        // 5. The search row.
        let rows = CleanDevMacProvider.shared.search(SearchQuery("cdm"))
        assertEqual(rows.first?.id, CleanDevMacProvider.resultID, "'cdm' finds Clean Dev Mac")
        assertEqual(rows.first?.score, 95, "...as an exact keyword")
        if case .runQuickAction(let script, let usesOsascript) = rows.first?.action {
            assertEqual(script, CleanDevMacProvider.openScript, "The row opens the cleaner")
            assertTrue(!usesOsascript, "...and runs nothing itself")
        } else {
            assertTrue(false, "The row's action is the cleaner's sentinel")
        }
        assertEqual(CleanDevMacProvider.shared.search(SearchQuery("clean dev mac")).first?.score, 100, "The full name is exact")
        assertEqual(CleanDevMacProvider.shared.search(SearchQuery("derived data")).first?.title, "Clean Dev Mac", "A cache name finds it")
        assertTrue(CleanDevMacProvider.shared.search(SearchQuery("zzqx")).isEmpty, "Unrelated queries do not")
        let engine = SearchEngine.shared.searchImmediate(SearchQuery("cdm"))
        assertTrue(((engine[.topHit] ?? []) + (engine[.quickActions] ?? [])).contains { $0.id.hasSuffix(CleanDevMacProvider.resultID) },
                   "Search shows the row")
        assertEqual(SearchHistoryManager.persistableSubtitle(itemId: CleanDevMacProvider.resultID, subtitle: "12.00 GB reclaimable"),
                    CleanDevMacProvider.fixedSubtitle, "Search history never keeps a scan's sizes")

        var snapshot = CleanDevMacProvider.Snapshot()
        assertTrue(CleanDevMacProvider.subtitle(for: snapshot).contains("↵ Scan"), "Before a scan the row offers one")
        snapshot.phase = .measuring(done: 3, total: 9)
        assertEqual(CleanDevMacProvider.subtitle(for: snapshot), "Measuring reclaimable space… 3 of 9", "A scan shows its progress")
        snapshot.phase = .ready
        snapshot.entries = scan.entries
        assertTrue(CleanDevMacProvider.subtitle(for: snapshot).hasPrefix("\(CleanDevMacEngine.humanKB(unique)) reclaimable in 3 categories"),
                   "A scan's total shows on the row")
        snapshot.entries = []
        assertTrue(CleanDevMacProvider.subtitle(for: snapshot).hasPrefix("Nothing to reclaim"), "A clean Mac says so")

        print("✅ CleanDevMacProvider passed all tests!\n")
    }

    // MARK: - What a clean left behind

    /// Every file below a home with what it holds, its mode and its time, every folder with its mode
    /// and every link with its target, but for the Trash and the log: putting files back must not
    /// open a folder up.
    static func homeSnapshot(_ home: String) -> [String: String] {
        var found: [String: String] = [:]
        guard let walk = FileManager.default.enumerator(atPath: home) else { return found }
        for case let name as String in walk {
            if [".Trash", ".cleandevmac"].contains(name) {
                walk.skipDescendants()
                continue
            }
            let path = home + "/" + name
            var info = stat()
            guard lstat(path, &info) == 0 else { continue }
            switch info.st_mode & S_IFMT {
            case S_IFDIR: found[name] = "folder \(String(info.st_mode & 0o7777, radix: 8))"
            case S_IFLNK: found[name] = "link to \((try? FileManager.default.destinationOfSymbolicLink(atPath: path)) ?? "?")"
            default: found[name] = "file \(String(info.st_mode & 0o7777, radix: 8)) \(info.st_mtimespec.tv_sec) \((try? String(contentsOfFile: path, encoding: .utf8)) ?? "?")"
            }
        }
        return found
    }

    static func trashItems(_ home: String) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: home + "/.Trash")) ?? []).sorted() }

    static func cleanLog(_ home: String) -> String { (try? String(contentsOfFile: home + "/.cleandevmac/clean.log", encoding: .utf8)) ?? "" }

    /// A way back the log gives, run as written: the first, or the one for a folder that was
    /// dragged out of the Trash.
    static func runLoggedUndo(_ home: String, dragged: Bool = false) -> Int32 {
        let (start, marker) = dragged ? ("  if that says", ", then: ") : ("  to undo", ", with Claude quit: ")
        guard let line = cleanLog(home).components(separatedBy: "\n").last(where: { $0.hasPrefix(start) }),
              let command = line.range(of: marker).map({ String(line[$0.upperBound...]) }) else { return -1 }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = ["HOME": home, "PATH": "/usr/bin:/bin"]
        guard (try? process.run()) != nil else { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    // MARK: - Test 37b: Sessions archived in Claude desktop

    /// cdm's tests/test_claude_archived.sh, case by case, with its session numbers, then what only
    /// Lightspot does. A session does not regenerate, so most of it is about what must stay.
    static func testCleanDevMacArchivedSessions() {
        print("Testing CleanDevMac archived Claude sessions...")
        let fm = FileManager.default
        let root = NSTemporaryDirectory() + "lightspot-cdm-archived-\(getpid())"
        try? fm.removeItem(atPath: root)
        let home = root + "/home"
        try? fm.createDirectory(atPath: home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: root) }
        let physicalHome = CleanDevMacEngine.physicalPath(home)
        let app = home + "/Library/Application Support/Claude"
        let org = app + "/claude-code-sessions/acct-a/org-a", otherOrg = app + "/claude-code-sessions/acct-b/org-b"
        let scratch = app + "/scratch-workspaces/acct-a/org-a"
        let claude = home + "/.claude"
        let inApp = claude + "/projects/-Users-me-app", inBlog = claude + "/projects/-Users-me-blog"
        let patterns = ["~/Library/Application Support/Claude/claude-code-sessions/*/*"]

        @discardableResult
        func write(_ path: String, _ text: String = "x") -> String {
            try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            fm.createFile(atPath: path, contents: Data(text.utf8))
            return path
        }
        func mode(_ path: String, _ mode: Int) { try? fm.setAttributes([.posixPermissions: mode], ofItemAtPath: path) }
        /// A transcript's id, and session `n`'s record, whose own id is another one, as in the app.
        func id(_ n: Int) -> String { String(format: "%08d-0000-4000-8000-%012d", n, n) }
        func record(_ n: Int, in folder: String? = nil) -> String { (folder ?? org) + "/local_\(id(9000 + n)).json" }
        func session(_ n: Int, _ fields: String = "", archived: String = "true", in folder: String? = nil) {
            write(record(n, in: folder), """
                {"sessionId":"local_\(id(9000 + n))","cliSessionId":"\(id(n))","cwd":"/Users/me/app","title":"Session \(n)"\(fields),"isArchived":\(archived)}
                """)
        }
        /// A transcript with its folder of subagent files, and what the two are.
        @discardableResult
        func transcript(_ n: Int, in folder: String? = nil) -> [String] {
            let path = (folder ?? inApp) + "/" + id(n)
            write(path + "/subagents/agent-a.jsonl", "agent \(n)")
            write(path + ".jsonl", "transcript \(n)")
            return [path, path + ".jsonl"]
        }
        /// A folder with work in it.
        @discardableResult
        func work(_ folder: String) -> String {
            write(folder + "/work", "work")
            return folder
        }
        func offered(_ planned: Set<String>? = nil, claudeFolder: String? = nil, patterns other: [String]? = nil) -> [CleanDevMacEngine.ArchivedUnit] {
            CleanDevMacEngine.archivedSessions(patterns: other ?? patterns, claudeFolder: claudeFolder ?? claude,
                                               home: home, physicalHome: physicalHome, planned: planned.map { ($0, Date()) })
        }

        // 1. What the scan offers: cdm's own sessions, by cdm's own numbers.
        session(1, #","isStarred":false"#); transcript(1)                       // archived, all there...
        try? fm.copyItem(atPath: record(1), toPath: record(1) + ".tmp")          // ...with a copy a save left half way
        // Its transcript aged out long ago, and what else it names is not a session's id.
        let short = String(id(2).dropLast())
        session(2, #","priorCliSessionIds":["memory","\#(short)",""]"#); write(inApp + "/\(short).jsonl")
        session(3, #","parent":{"isArchived":true}"#, archived: "false"); transcript(3)  // open, whatever it holds inside
        session(4); transcript(4)                                                // archived here, in use from another account
        session(5, #","priorCliSessionIds":["\#(id(4))"]"#, archived: "false", in: otherOrg); transcript(5)
        session(6); transcript(6)                                                // archived, and running
        write(claude + "/sessions/77.json", #"{"pid":77,"sessionId":"\#(id(6))"}"#)
        session(7); transcript(7)                                                // a record cut short names it
        write(record(70), #"{"sessionId":"local_x","cliSessionId":"\#(id(7))","isArch"#)
        session(8, #","priorCliSessionIds":["\#(id(18))"],"overflowCliSessionIds":["\#(id(28))"],"unarchivedCliSessionId":"\#(id(38))""#)
        transcript(8)                                                            // one session, four transcripts
        for n in [18, 28, 38] { transcript(n, in: inBlog) }
        session(9, #","worktreePath":"\#(work(home + "/wt/live"))""#); transcript(9)     // its worktree is still there
        work(home + "/repo/.git/worktrees/gone")                                 // its worktree is gone, git's note of it is not
        session(10, #","worktreePath":"\#(home)/wt/gone","gitAnchors":[{"gitDir":"\#(home)/repo/.git/worktrees/gone"}]"#); transcript(10)
        write(scratch + "/scratch-2026-01-01-aaaaaa/notes.md")
        session(11, #","originCwd":"\#(scratch)/scratch-2026-01-01-aaaaaa/sub""#); transcript(11)     // files of its own
        try? fm.createDirectory(atPath: scratch + "/scratch-2026-01-02-bbbbbb", withIntermediateDirectories: true)
        session(12, #","originCwd":"\#(scratch)/scratch-2026-01-02-bbbbbb""#, archived: " true"); transcript(12)   // an empty folder
        session(13, #","sshConfig":{"sshHost":"box"}"#); transcript(13)          // its transcript is on another machine
        // Pinned, one that went on from it, and one that went on from that; twice, the other way round.
        session(14, #","isStarred":true"#); session(33, #","isStarred":true"#)
        for (n, prior) in [(16, 14), (19, 16), (32, 33), (31, 32)] { session(n, #","priorCliSessionIds":["\#(id(prior))"]"#) }
        for n in [14, 16, 19, 31, 32, 33] { transcript(n) }
        session(15, #","title":"Esc \u001b[41m and\nnewline","priorCliSessionIds":["\#(id(1))"]"#)
        transcript(15); transcript(15, in: inBlog)                               // in two projects, and it went on from 1
        // Work each of these left behind, named by a field of its own.
        session(20, #","keptWorktreeLeftover":{"path":"\#(work(home + "/wt/20"))"}"#)
        session(21, #","enteredWorktree":{"path":"\#(work(home + "/wt/21"))"}"#)
        session(22, #","folderWorktrees":[{"worktreePath":"\#(work(home + "/wt/22"))"}]"#)
        session(23, #","worktreeLazy":{"path":"\#(work(home + "/wt/23"))"}"#)
        session(24, #","folderPlace":{"cwd":"\#(work(home + "/repo/.claude/worktrees/calm-owl"))/app"}"#)
        session(25, #","scratchCarried":{"from":["\#(work(scratch + "/scratch-2026-01-03-cccccc"))"]}"#)
        let unreadable = work(scratch + "/scratch-2026-01-04-dddddd")
        session(26, #","originCwd":"\#(unreadable)""#)
        for n in 20...26 { transcript(n) }
        mode(unreadable, 0o000)
        write(inApp + "/memory/MEMORY.md", "note")
        // Beside the records, and none of them one.
        write(org + "/archived-sessions.idx", #"{"v":1,"archived":["local_\#(id(9001))"]}"#)
        write(org + "/deleted_" + id(9099), "1780000000000")
        write(org + "/scheduled-tasks.json", #"{"isArchived":true}"#)
        write(record(3) + ".tmp", #"{"isArchived":true}"#)
        // A project folder whose name is two lines: its first line is another folder, not to be moved.
        let odd = transcript(1, in: claude + "/projects/-odd\nname")
        write(claude + "/projects/-odd/keep")

        // Lightspot's own: what else must count as named, or as not archived.
        session(40); session(41, #","laterField":{"ids":["\#(id(40))"]}"#, archived: "false")   // a field of a later version
        session(42)                                                              // a record cut inside a character
        fm.createFile(atPath: record(43), contents: Data(#"{"cliSessionId":"\#(id(42))","title":"caf"#.utf8) + [0xC3])
        // Not the boolean, in one that has it further down.
        for (n, value) in [(44, "1"), (45, #""true""#)] { session(n, #","parent":{"isArchived":true}"#, archived: value) }
        session(46)                                                              // a process's file, whatever its field
        write(claude + "/sessions/78.json", #"{"pid":78,"resumedFrom":"\#(id(46))"}"#)
        session(47, #","worktreePath":"\#(home)/Documents/app/.claude/worktrees/gone""#)  // where macOS would ask
        session(50, #","folderPermissions":{"\#(work(home + "/repo/.claude/worktrees/keen-fox"))":"allow"}"#)   // a path that is a key
        for n in [40, 42, 44, 45, 46, 47, 50] { transcript(n) }
        try? fm.createDirectory(atPath: root + "/outside", withIntermediateDirectories: true)
        try? fm.createSymbolicLink(atPath: claude + "/projects/-linked", withDestinationPath: root + "/outside")
        session(48); let refused = transcript(48, in: claude + "/projects/-linked")   // the gate refuses its transcript...
        session(49, #","priorCliSessionIds":["\#(id(48))"]"#); transcript(49)     // ...which this one shares

        func files(_ numbers: [Int], in folder: String? = nil) -> [String] {
            numbers.flatMap { [(folder ?? inApp) + "/" + id($0), (folder ?? inApp) + "/" + id($0) + ".jsonl"] }
        }
        // 1 and 15 share a transcript, so they go together.
        let whole = [
            files([1]) + odd + [record(1) + ".tmp", record(1)] + files([15]) + files([15], in: inBlog) + [record(15)],
            [record(2)],
            files([8]) + files([38, 18, 28], in: inBlog) + [record(8)],
            files([10]) + [record(10)],
            files([12]) + [record(12)],
        ]
        let sessions = offered()
        assertEqual(sessions.map(\.paths), whole, "Every archived session nothing needs, whole, its record last, and nothing else")
        assertEqual(sessions.map(\.sessions), [2, 1, 1, 1, 1], "...six of them")
        let paths = Set(sessions.flatMap(\.paths))
        for (n, why) in [
            (3, "an open session"), (4, "one an open record in another account names"), (6, "a running session"),
            (7, "one a record that does not parse names"), (9, "one whose worktree is still there"),
            (20, "one whose worktree the app could not remove"), (21, "one that went into a worktree by itself"),
            (22, "one with a worktree of its second folder"), (23, "one whose worktree was made after it started"),
            (24, "one that worked below .claude/worktrees"), (11, "one with files in its scratch folder"),
            (25, "one that left files in a scratch folder"), (26, "one whose scratch folder cannot be read"),
            (13, "one that ran on another machine"), (14, "a pinned one"), (16, "one that shares a pinned one's transcript"),
            (19, "one that shares a transcript with that"), (33, "another pinned one"), (32, "one that shares its transcript"),
            (31, "one that shares a transcript with that, read the other way round"),
            (40, "one an open record names in a field Lightspot doesn't know"), (42, "one a record cut inside a character names"),
            (44, "one whose isArchived is a 1"), (45, "one whose isArchived is text"), (46, "one a process's file names, whatever the field"),
            (47, "one whose worktree is where macOS would ask before Lightspot looks"), (50, "one whose worktree is a key of its record"),
            (48, "one with a transcript the safety gate refuses"), (49, "one that shares that transcript"),
        ] {
            assertTrue(!paths.contains(record(n)) && !files([n]).contains(where: paths.contains), "Kept: \(why)")
        }
        assertTrue(!refused.contains(where: paths.contains), "...and nothing behind a link out of the home is offered")
        mode(unreadable, 0o700)

        // The transcripts are in the folder Claude Code is told to use.
        let elsewhere = transcript(2, in: home + "/alt/projects/x")
        assertEqual(offered(claudeFolder: home + "/alt").first { $0.paths.last == record(2) }?.paths, elsewhere + [record(2)],
                    "Another config folder: its transcripts")
        assertEqual(offered(patterns: ["~/nowhere/*/*"]).count, 0, "No Claude desktop: nothing")

        // What can't be told might name any of them: a link that leads to itself stands in for a file
        // macOS won't open. What isn't a file, or isn't this account's to read, names nothing.
        for path in [org + "/local_loop.json", claude + "/sessions/loop.json"] {
            try? fm.createSymbolicLink(atPath: path, withDestinationPath: path)
            assertEqual(offered().count, 0, "Nothing is offered while \((path as NSString).lastPathComponent) can't be read")
            try? fm.removeItem(atPath: path)
        }
        for path in [org + "/local_fifo.json", claude + "/sessions/fifo.json"] { mkfifo(path, 0o600) }
        write(claude + "/projects/.DS_Store")
        let locked = claude + "/projects/-locked"
        write(locked + "/notes")
        mode(locked, 0o000)
        assertEqual(offered(), sessions, "A FIFO, a stray file and a folder of another account's change nothing, and are not waited for")
        mode(locked, 0o700)
        for path in [org + "/local_fifo.json", claude + "/sessions/fifo.json", claude + "/projects/.DS_Store", locked] { try? fm.removeItem(atPath: path) }
        // The same for the folder of the running processes' files and for one of records.
        let running = claude + "/sessions", closedOrg = app + "/claude-code-sessions/acct-c/org-c"
        try? fm.moveItem(atPath: running, toPath: running + "-aside")
        try? fm.createSymbolicLink(atPath: running, withDestinationPath: running)
        assertEqual(offered().count, 0, "Nothing is offered while the folder of the running processes can't be read")
        try? fm.removeItem(atPath: running)
        write(running)
        write(record(80, in: closedOrg))
        mode(closedOrg, 0o000)
        assertEqual(Set(offered().compactMap(\.paths.last)), Set((sessions.compactMap(\.paths.last) + [record(6), record(46)])),
                    "With a file in its place nothing runs, and a folder of records that isn't this account's to read names nothing")
        mode(closedOrg, 0o700)
        for path in [running, (closedOrg as NSString).deletingLastPathComponent] { try? fm.removeItem(atPath: path) }
        try? fm.moveItem(atPath: running + "-aside", toPath: running)
        assertEqual(offered(), sessions, "All as before")

        // The clean's second look: only what is in the plan too, and a session whole or not at all.
        assertEqual(offered(paths), sessions, "Nothing changed: the same sessions")
        assertEqual(offered(paths.subtracting([record(10)])).map { $0.paths.last }, [15, 2, 8, 12].map { record($0) }, "One the plan doesn't hold stays")
        for new in [files([1])[1], record(1) + ".tmp"] {
            assertEqual(offered(paths.subtracting([new])).map { $0.paths.last }, [2, 8, 10, 12].map { record($0) },
                        "One with a transcript, or a save cut short, that is new since the plan stays whole, with the one that shares it")
        }

        for (path, folder) in [
            ("/a/scratch-workspaces/x/y/one/sub/file", "/a/scratch-workspaces/x/y/one"), ("/a/scratch-workspaces/x/y", nil),
            ("/r/.claude/worktrees/owl", "/r/.claude/worktrees/owl"), ("/r/.claude/worktrees/owl/.claude/worktrees/in", "/r/.claude/worktrees/owl"),
            ("/r/.claude/worktrees/", nil), ("/r/.git/worktrees/owl", nil), ("/r/worktrees/owl", nil), ("see /r/.claude/worktrees/owl", nil),
        ] {
            assertEqual(CleanDevMacEngine.workFolder(in: path), folder, "The worktree or scratch folder in \(path)")
        }
        // Claude Code's own replace(/[^a-zA-Z0-9]/g, "-"): an emoji is two characters to JavaScript.
        assertEqual(CleanDevMacEngine.projectName(for: "/Users/me/\u{E1}pp_2.0 \u{1F642}Z"), "-Users-me--pp-2-0---Z", "The project folder of a path")
        assertEqual(CleanDevMacEngine.sessionIDs(in: Data("0\(id(1))0 \(id(2).uppercased().replacingOccurrences(of: "0", with: "A")) \(id(3).dropLast())".utf8)), [id(1)],
                    "An id is found inside other text; upper case and one cut short are not ids")

        // 2. The row, through the provider.
        func environment(_ home: String, moving: Bool = true) -> CleanDevMacProvider.Environment {
            var environment = CleanDevMacProvider.Environment(
                home: home, bundledRules: bundledCdmRules, processEnvironment: [:], fetchRemoteRules: { $0(nil) },
                moveToTrash: { url in try FileManager.default.moveItem(atPath: url.path, toPath: home + "/.Trash/" + url.lastPathComponent) }
            )
            if moving { environment.moveSessionFile = { try CleanDevMacEngine.move($0, to: $1) } }
            return environment
        }
        let archivedRule = CleanDevMacRule(kind: .claudeArchived, icon: "📦", name: "Archived", desc: "D.", method: .trash, isDefault: false,
                                           patterns: patterns, procs: ["Claude"])
        let oldRule = CleanDevMacRule(kind: .claudeTranscripts, icon: "💬", name: "Old", desc: "T.", method: .trash, isDefault: false,
                                      patterns: ["~/.claude/projects/*"], procs: [], idleDays: 30)
        let trashRule = CleanDevMacRule(kind: .paths, icon: "🗑", name: "Trash", desc: "", method: .emptytrash, isDefault: false,
                                        patterns: ["~/.Trash"], procs: [])
        func ruleSet(_ rules: [CleanDevMacRule]) -> CleanDevMacRuleSet { CleanDevMacRuleSet(rules: rules, terminalOnly: [], source: .bundled) }
        let provider = CleanDevMacProvider(environment: environment(home))
        for n in [1, 3, 4] {
            try? fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -45 * 86_400)], ofItemAtPath: inApp + "/\(id(n)).jsonl")
        }
        for rules in [[archivedRule, oldRule], [oldRule, archivedRule]] {
            let entries = provider.scanEntries(ruleSet(rules)).entries
            let row = entries.first { $0.rule.name == "Archived" }
            assertEqual(row?.paths, sessions.flatMap(\.paths), "One row holds them all")
            assertEqual(row?.rule.desc, "6 sessions. D.", "...counted by session")
            assertEqual(row.map { Set($0.methods) }, [.trash], "...for the Trash")
            assertEqual(row?.rule.isDefault, false, "...unticked")
            assertEqual(CleanDevMacProvider.runningApps(for: [row].compactMap { $0 }, running: ["Claude", "claude"]), ["Claude"], "...naming the app to quit")
            assertEqual(entries.first { $0.rule.name == "Old" }?.paths, [3, 4].flatMap { files([$0]).reversed() },
                        "The old transcripts' row leaves out what that one offers, and only that, whichever rule comes first")
        }
        assertEqual(provider.scanEntries(ruleSet([oldRule])).entries.first?.rule.desc, "3 sessions. T.", "Without the archived sessions' rule it offers them too")

        // 3. The clean. Past the scan, 2 is unarchived and 10 resumed; 17 has a transcript that won't move,
        //    in a folder that can't be written to, after one that does.
        for folder in [home, home + "/Library", app, claude] { mode(folder, 0o700) }
        session(17); transcript(17)
        let stuck = transcript(17, in: locked)
        mode(locked, 0o500)
        let rules = ruleSet([archivedRule])
        let untouched = homeSnapshot(home)
        guard let row = provider.scanEntries(rules).entries.first else { return assertTrue(false, "The row is there to clean") }
        assertEqual(row.rule.desc, "7 sessions. D.", "Seven at scan time")
        assertEqual(homeSnapshot(home), untouched, "A scan changes nothing")
        let refusing = CleanDevMacProvider(environment: environment(home, moving: false)).performClean([row])
        assertEqual(refusing.removedCount, 0, "Without an environment that says how, nothing moves")
        assertEqual(homeSnapshot(home), untouched, "...and every session is as it was")

        session(2, archived: "false")
        write(claude + "/sessions/88.json", #"{"pid":88,"sessionId":"\#(id(10))"}"#)
        let before = homeSnapshot(home)
        var reported = 0
        let receipt = provider.performClean([row]) { reported = $0 }
        let moved = whole[0] + whole[2] + whole[4]
        assertEqual(trashItems(home).count, 1, "One new folder in the Trash")
        let folder = trashItems(home).first ?? ""
        assertTrue(folder.range(of: #"^Archived Claude sessions 20\d{6}-\d{6}$"#, options: .regularExpression) != nil, "...named by the time: \(folder)")
        for made in ["", "/.claude/projects"] {
            assertEqual((try? fm.attributesOfItem(atPath: home + "/.Trash/" + folder + made))?[.posixPermissions] as? Int, 0o700, "...for this account alone")
        }
        assertEqual(receipt.sessionsFolder, folder, "...which the receipt names")
        for path in moved {
            assertTrue(!fm.fileExists(atPath: path) && fm.fileExists(atPath: home + "/.Trash/" + folder + path.dropFirst(home.count)),
                       "Moved, at the path it had: \(path.dropFirst(home.count))")
        }
        assertEqual(try? String(contentsOfFile: home + "/.Trash/\(folder)/.claude/projects/-Users-me-blog/\(id(28))/subagents/agent-a.jsonl", encoding: .utf8),
                    "agent 28", "...with what it held")
        assertTrue(fm.fileExists(atPath: record(2)), "Unarchived since the scan: stays")
        assertTrue(whole[3].allSatisfy { fm.fileExists(atPath: $0) }, "Resumed since the scan: stays, record and all")
        assertTrue((files([17]) + stuck + [record(17)]).allSatisfy { fm.fileExists(atPath: $0) }, "One with a file that won't move stays whole")
        assertEqual(homeSnapshot(home), before.filter { file in !moved.contains { home + "/" + file.key == $0 || (home + "/" + file.key).hasPrefix($0 + "/") } },
                    "Nothing else is touched")
        assertEqual(receipt.removedCount, moved.count, "The receipt counts what moved")
        assertEqual(receipt.freedKB, zip(row.paths, row.sizes).filter { moved.contains($0.0) }.reduce(0) { $0 + $1.1 }, "...and its size")
        assertTrue(receipt.movedToTrash, "...says it went to the Trash")
        assertEqual(receipt.problems.suffix(2), ["Kept 1 archived session with a file that would not move", "Left 2 archived sessions that changed since the scan"],
                    "...and how many stayed, and why")
        assertEqual(receipt.problems.count, 3, "...naming the file that wouldn't move")
        assertEqual(reported, row.paths.count, "The progress ends on every path")
        for line in ["  trashed: 4 of 7 sessions, in ~/.Trash/\(folder)\n", "  to undo, with Claude quit: cd ~/.Trash/\"\(folder)\" && pax -rwk -pe . ~\n",
                     "\"Operation not permitted\", drag that folder from the Trash to your home folder in Finder, then: cd ~/\"\(folder)\" && pax -rwk -pe . ~\n",
                     "  failed to trash: ~/.claude/projects/-locked/\(id(17))", "  kept: 1 with a file that would not move\n",
                     "  left alone: 2 that changed since the scan\n"] {
            assertTrue(cleanLog(home).contains(line), "The log says '\(line)'")
        }
        assertEqual(cleanLog(home).components(separatedBy: "trashed: ").count, 2, "...in one line for the lot")
        assertEqual(runLoggedUndo(home), 0, "The command the log gives runs")
        assertEqual(homeSnapshot(home), before, "...and puts back exactly what was there, with no folder's mode changed")

        // A file that will not come back either: Claude wrote a new one meanwhile.
        try? fm.removeItem(atPath: home + "/.Trash")
        var oneWay = environment(home)
        let going = files([17])
        oneWay.moveSessionFile = { path, destination in
            guard going.contains(path) else { throw CocoaError(path.contains("/.Trash/") ? .fileWriteFileExists : .fileWriteNoPermission) }
            try CleanDevMacEngine.move(path, to: destination)
        }
        let lost = CleanDevMacProvider(environment: oneWay).performClean([row])
        assertEqual(lost.removedCount, 0, "Nothing went to the Trash whole")
        for path in going {
            assertTrue(!fm.fileExists(atPath: path) && lost.problems.contains("Could not put back ~\(path.dropFirst(home.count)): it is in the Trash"),
                       "The receipt says which file is still in the Trash")
            assertTrue(cleanLog(home).contains("  failed to put back: ~\(path.dropFirst(home.count)) ("), "...and so does the log")
        }
        assertEqual(lost.sessionsFolder, trashItems(home).first, "...and in which folder")
        assertEqual(cleanLog(home).components(separatedBy: "trashed: ").count, 2, "...where no session went")
        assertEqual(runLoggedUndo(home), 0, "...with the command that puts it back")
        assertEqual(homeSnapshot(home), before, "...which leaves everything as it was")

        // A session that gained a transcript, or whose project folder now leads elsewhere, since the scan.
        try? fm.removeItem(atPath: home + "/.Trash")
        let gained = transcript(12, in: inBlog)
        try? fm.moveItem(atPath: claude + "/projects/-odd\nname", toPath: root + "/outside/moved")
        try? fm.createSymbolicLink(atPath: claude + "/projects/-odd\nname", withDestinationPath: root + "/outside/moved")
        mode(locked, 0o700)
        let later = provider.performClean([row])
        assertEqual(later.removedCount, whole[2].count + 5, "8 and 17 moved...")
        assertTrue((whole[4] + gained).allSatisfy { fm.fileExists(atPath: $0) }, "...12 stays whole, with its new transcript")
        assertTrue((files([1, 15]) + [record(1), record(15), root + "/outside/moved/\(id(1)).jsonl"]).allSatisfy { fm.fileExists(atPath: $0) },
                   "...and 1, which leads out of the home now, stays with the one that shares it")
        assertEqual(later.problems, ["Left 5 archived sessions that changed since the scan"], "...as the receipt says")

        // The row that empties the Trash ticked as well, further down: what was in it goes for good,
        // what this clean moves there must not.
        write(home + "/.Trash/old")
        session(2)
        let both = provider.scanEntries(ruleSet([archivedRule, trashRule])).entries.sorted { $0.id < $1.id }
        assertEqual(both.map(\.rule.name), ["Archived", "Trash"], "The Trash's row comes after")
        _ = provider.performClean(both)
        assertTrue(!fm.fileExists(atPath: home + "/.Trash/old"), "With the Trash emptied in the same clean, what was in it is gone")
        assertEqual(trashItems(home).count, 1, "...and the sessions are still there to restore")
        assertTrue(fm.fileExists(atPath: home + "/.Trash/\(trashItems(home).first ?? "")" + record(2).dropFirst(home.count)), "...with their records")

        // Nothing left to take: no folder in the Trash, and it says why.
        try? fm.removeItem(atPath: home + "/.Trash")
        let nothing = provider.performClean([CleanDevMacProvider.Entry(id: 0, rule: archivedRule, paths: [record(3)], sizes: [4])])
        assertTrue(!fm.fileExists(atPath: home + "/.Trash"), "A session no longer offered: nothing moved, nothing made")
        assertEqual(nothing.problems, ["Left 1 archived session that changed since the scan"], "...and the receipt says so")
        assertTrue(!nothing.movedToTrash && nothing.sessionsFolder == nil && nothing.freedKB == 0, "...and claims nothing")

        // 4. ~/.claude and a project folder as links into the home (a dotfiles folder), another project
        //    folder and an account's records that go by two names. The files keep their real place.
        let linkedHome = root + "/linked"
        let store = linkedHome + "/dotfiles/claude"
        write(store + "/settings.json")
        try? fm.createDirectory(atPath: store + "/projects", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: linkedHome + "/elsewhere", withIntermediateDirectories: true)
        try? fm.createSymbolicLink(atPath: linkedHome + "/.claude", withDestinationPath: "dotfiles/claude")
        try? fm.createSymbolicLink(atPath: store + "/projects/-b", withDestinationPath: linkedHome + "/elsewhere")
        try? fm.createSymbolicLink(atPath: store + "/projects/-c", withDestinationPath: "./-a")
        let linkedRecords = linkedHome + app.dropFirst(home.count) + "/claude-code-sessions"
        session(1, in: linkedRecords + "/a/o")
        try? fm.createSymbolicLink(atPath: linkedRecords + "/b", withDestinationPath: "a")
        transcript(1, in: linkedHome + "/.claude/projects/-a")
        transcript(1, in: linkedHome + "/.claude/projects/-b")
        let linkedBefore = homeSnapshot(linkedHome)
        let linkedProvider = CleanDevMacProvider(environment: environment(linkedHome))
        let linkedRow = linkedProvider.scanEntries(rules).entries
        assertEqual(linkedRow.first?.rule.desc, "1 session. D.", "A record found by two names counts once")
        let linked = linkedProvider.performClean(linkedRow)
        assertEqual(linked.removedCount, 5, "A session behind links inside the home is moved whole")
        assertTrue(fm.fileExists(atPath: linkedHome + "/.Trash/\(linked.sessionsFolder ?? "")/dotfiles/claude/projects/-a/\(id(1)).jsonl"), "...from its real place")
        assertEqual(runLoggedUndo(linkedHome), 0, "...so that the command the log gives runs")
        assertEqual(homeSnapshot(linkedHome), linkedBefore, "...and puts everything back, links and all")

        // 5. cdm's cases for what a scan can't see, what changes after it, and what won't move, each in
        //    a home of its own.
        struct Place {
            let home: String
            func org(_ account: String) -> String { home + "/Library/Application Support/Claude/claude-code-sessions/acct-\(account)/org-\(account)" }
            func project(_ name: String) -> String { home + "/.claude/projects/-Users-me-\(name)" }
        }
        func place(_ name: String) -> Place {
            let place = Place(home: root + "/" + name)
            for folder in [place.org("a"), place.project("app"), place.project("blog"), place.home + "/.claude/sessions"] {
                try? fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
            }
            return place
        }
        func scan(_ place: Place) -> CleanDevMacProvider.Entry? { CleanDevMacProvider(environment: environment(place.home)).scanEntries(rules).entries.first }
        /// The sessions a row offers, by number.
        func numbers(_ row: CleanDevMacProvider.Entry?) -> [Int] {
            (row?.paths ?? []).filter(CleanDevMacEngine.isSessionRecord).compactMap { path in
                path.range(of: "/local_").flatMap { Int(path[$0.upperBound...].prefix(8)) }.map { $0 - 9000 }
            }.sorted()
        }

        // A transcript that isn't found has aged out, unless it is in a folder that can't be listed: without
        // its record it would come back as a session of its own once it can. Claude Code names that folder
        // after the one the session ran in: 1 ran in the blog, 4 on a disk, and 2 and 3 elsewhere.
        let unseen = place("unseen")
        session(1, #","originCwd":"/Users/me/blog""#, in: unseen.org("a")); transcript(1, in: unseen.project("blog"))
        session(2, in: unseen.org("a")); transcript(2, in: unseen.project("app"))
        session(3, in: unseen.org("a"))
        session(4, #","originCwd":"/Volumes/ext.1/a b""#, in: unseen.org("a"))
        assertEqual(numbers(scan(unseen)), [1, 2, 3, 4], "Every project folder can be read: all four are offered")
        mode(unseen.project("blog"), 0o000)
        assertEqual(numbers(scan(unseen)), [2, 3, 4], "One that can't be read: not the session that ran there")
        mode(unseen.project("blog"), 0o700)
        let disk = unseen.home + "/.claude/projects/-Volumes-ext-1-a-b"
        try? fm.createSymbolicLink(atPath: disk, withDestinationPath: root + "/ejected/history")
        assertEqual(numbers(scan(unseen)), [1, 2, 3], "One on a disk that isn't there now: nor that one")
        try? fm.removeItem(atPath: disk)
        try? fm.moveItem(atPath: unseen.home + "/.claude/projects", toPath: unseen.home + "/elsewhere")
        assertEqual(numbers(scan(unseen)), [], "No project folders where Lightspot looks: nothing is offered")
        try? fm.moveItem(atPath: unseen.home + "/elsewhere", toPath: unseen.home + "/.claude/projects")
        // To another volume a move is a copy and a delete, and can stop half way. Here it is the Trash that
        // is on another one, the system's.
        try? fm.createSymbolicLink(atPath: unseen.home + "/.Trash", withDestinationPath: "/System/Library")
        assertTrue(CleanDevMacEngine.volume(of: unseen.home + "/.Trash")?.mountPoint != CleanDevMacEngine.volume(of: unseen.home)?.mountPoint, "Premise: another volume")
        assertEqual(numbers(scan(unseen)), [], "A Trash on another volume than the sessions: nothing is offered")

        // Changed since the scan: 1 gained a transcript, which 2 shares; one archived since went on from 3;
        // 4's is gone, as with a disk that was ejected; 8 and 9 were gone on with. All stay whole. 5 and 7
        // have folders with accents, written each of the two ways, and only 5's record was saved again.
        let grown = place("grown")
        let accented = [5: grown.home + "/.claude/projects/-ti\u{1EBF}ng", 7: grown.home + "/.claude/projects/-cafe\u{301}"]
        for n in [1, 2, 3, 4, 5, 7, 8, 9] {
            session(n, n == 2 ? #","priorCliSessionIds":["\#(id(1))"]"# : "", in: grown.org("a"))
            transcript(n, in: accented[n] ?? grown.project("app"))
        }
        let grownRow = scan(grown)
        assertEqual(numbers(grownRow), [1, 2, 3, 4, 5, 7, 8, 9], "Eight at scan time")
        transcript(1, in: grown.project("blog"))
        session(6, #","priorCliSessionIds":["\#(id(3))"]"#, in: grown.org("a"))
        try? fm.removeItem(atPath: files([4], in: grown.project("app"))[1])
        write(files([8], in: grown.project("app"))[1], "more")
        write(files([9], in: grown.project("app"))[0] + "/tool-result")
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: record(5, in: grown.org("a")))
        let grownBefore = homeSnapshot(grown.home)
        let grownProvider = CleanDevMacProvider(environment: environment(grown.home))
        let grownReceipt = grownProvider.performClean([grownRow].compactMap { $0 })
        let left = homeSnapshot(grown.home)
        assertEqual(grownBefore.keys.filter { left[$0] == nil && grownBefore[$0]?.hasPrefix("file") == true }.sorted(),
                    [5, 7].flatMap { n in [record(n, in: grown.org("a")), files([n], in: accented[n])[0] + "/subagents/agent-a.jsonl", files([n], in: accented[n])[1]] }
                        .map { String($0.dropFirst(grown.home.count + 1)) }.sorted(), "Only those that nothing happened to are gone")
        assertEqual(grownReceipt.problems, ["Left 6 archived sessions that changed since the scan"], "...and the receipt says how many stayed")
        assertEqual(numbers(scan(grown)), [1, 2, 3, 4, 6, 8, 9], "The next scan offers those as they are now")

        // A session goes whole, or stays whole. 2's second transcript is in a folder that can't be written
        // to, and so are 7's and 3's record. 7 went on from 6 and from 5, which have nothing else in common.
        let held = place("held")
        for (n, account, prior) in [(1, "a", []), (2, "b", [12]), (3, "c", []), (4, "d", []), (5, "a", []), (6, "b", []), (7, "d", [6, 5, 17])] as [(Int, String, [Int])] {
            session(n, #","priorCliSessionIds":[\#(prior.map { "\"\(id($0))\"" }.joined(separator: ","))]"#, in: held.org(account))
            transcript(n, in: held.project("app"))
        }
        for n in [12, 17] { transcript(n, in: held.project("blog")) }
        for folder in [held.project("blog"), held.org("c")] { mode(folder, 0o500) }
        let heldProvider = CleanDevMacProvider(environment: environment(held.home))
        let heldBefore = homeSnapshot(held.home)
        if let row = scan(held) {
            _ = heldProvider.performClean([CleanDevMacProvider.Entry(id: row.id, rule: row.rule, paths: row.paths, sizes: row.sizes)])
            assertEqual(homeSnapshot(held.home), heldBefore, "A row that doesn't say when it was scanned: every transcript may be newer")
        }
        let heldReceipt = heldProvider.performClean([scan(held)].compactMap { $0 })
        let heldAfter = homeSnapshot(held.home)
        assertEqual(heldBefore.keys.filter { heldAfter[$0] == nil && heldBefore[$0]?.hasPrefix("file") == true }.sorted(),
                    [(1, "a"), (4, "d")].flatMap { n, account in [record(n, in: held.org(account)), files([n], in: held.project("app"))[0] + "/subagents/agent-a.jsonl", files([n], in: held.project("app"))[1]] }
                        .map { String($0.dropFirst(held.home.count + 1)) }.sorted(), "Only sessions that could go whole are gone")
        assertEqual(heldReceipt.problems.last, "Kept 5 archived sessions with a file that would not move",
                    "...and one that another, stuck one went on from is kept with it")
        assertEqual(heldReceipt.problems.filter { $0.hasPrefix("Could not trash ~/") }.count, 3, "...naming the three files")
        // macOS lets only the app that put something in the Trash read it there. From any other one, the
        // folder has to be dragged to the home folder first, where other accounts may look.
        let dragged = held.home + "/" + (heldReceipt.sessionsFolder ?? "none")
        try? fm.moveItem(atPath: held.home + "/.Trash/" + (heldReceipt.sessionsFolder ?? "none"), toPath: dragged)
        let made = (fm.enumerator(atPath: dragged)?.compactMap { $0 as? String } ?? []).map { dragged + "/" + $0 }.filter { !$0.contains(id(1)) && !$0.contains(id(4)) && !$0.hasSuffix(".json") }
        assertEqual(Set(([dragged] + made).map { (try? fm.attributesOfItem(atPath: $0))?[.posixPermissions] as? Int }), [0o700], "No other account can look into the folder")
        assertEqual(runLoggedUndo(held.home, dragged: true), 0, "The command for a folder in the home folder runs")
        try? fm.removeItem(atPath: dragged)
        assertEqual(homeSnapshot(held.home), heldBefore, "...and puts back exactly what was there")
        // With only those that can't go left.
        session(1, archived: "false", in: held.org("a")); session(4, archived: "false", in: held.org("d"))
        let stuckBefore = homeSnapshot(held.home)
        let none = heldProvider.performClean([scan(held)].compactMap { $0 })
        assertEqual(homeSnapshot(held.home), stuckBefore, "When no session can go, none has changed")
        assertEqual(trashItems(held.home), [], "...the Trash has no empty folder")
        assertTrue(fm.fileExists(atPath: held.home + "/.Trash"), "...and is still there itself")
        assertTrue(none.sessionsFolder == nil && !none.movedToTrash && none.removedCount == 0, "...and there is nothing to undo")
        assertTrue(cleanLog(held.home).contains("  nothing to undo: no file stayed in the Trash\n"), "...as the log says after giving the command")
        // Nor does a file come back over one that took its place.
        let second = files([2], in: held.project("app"))[1]
        var replacing = environment(held.home)
        replacing.moveSessionFile = { path, destination in
            try CleanDevMacEngine.move(path, to: destination)
            if path == second { try Data("new".utf8).write(to: URL(fileURLWithPath: path)) }
        }
        let replaced = CleanDevMacProvider(environment: replacing).performClean([scan(held)].compactMap { $0 })
        assertTrue(replaced.problems.contains("Could not put back ~\(second.dropFirst(held.home.count)): it is in the Trash"), "What can't come back is named")
        assertEqual(try? String(contentsOfFile: held.home + "/.Trash/\(replaced.sessionsFolder ?? "")" + second.dropFirst(held.home.count), encoding: .utf8), "transcript 2", "...and still in the Trash")
        assertEqual(runLoggedUndo(held.home), 0, "The way back runs")
        assertEqual(try? String(contentsOfFile: second, encoding: .utf8), "new", "...and leaves the new transcript alone")
        for folder in [held.project("blog"), held.org("c")] { mode(folder, 0o700) }

        print("✅ CleanDevMac archived Claude sessions passed all tests!\n")
    }

    // MARK: - Test 37c: Cleans the app doesn't see through

    /// The files of session `n` in a home of `makeInterruptedHome`, in the order they move.
    static func interruptedSession(_ n: Int) -> [String] {
        let id = String(format: "%08d-0000-4000-8000-%012d", n, n)
        return [".claude/projects/-p/\(id)", ".claude/projects/-p/\(id).jsonl", "records/a/o/local_\(id).json"]
    }

    /// A home with a row for each kind of step: two caches, notes for the Trash, three archived
    /// Claude sessions, and one more cache.
    static func makeInterruptedHome(_ home: String) {
        func write(_ name: String, _ text: String) {
            let path = home + "/" + name
            try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: path, contents: Data(text.utf8))
        }
        for name in ["cache-a", "cache-b", "notes", "later"] { write(name + "/blob", name) }
        write(".Trash/old", "old")
        for n in 1...3 {
            let files = interruptedSession(n)
            write(files[0] + "/agent.jsonl", "agent \(n)")
            write(files[1], "transcript \(n)")
            write(files[2], #"{"cliSessionId":"\#((files[0] as NSString).lastPathComponent)","isArchived":true}"#)
        }
    }

    static var interruptedRules: CleanDevMacRuleSet {
        func rule(_ name: String, _ kind: CleanDevMacRule.Kind, _ method: CleanDevMacRule.Method, _ patterns: [String]) -> CleanDevMacRule {
            CleanDevMacRule(kind: kind, icon: "🧪", name: name, desc: "", method: method, isDefault: true, patterns: patterns, procs: [])
        }
        return CleanDevMacRuleSet(rules: [
            rule("Caches", .paths, .rm, ["~/cache-a", "~/cache-b"]), rule("Notes", .paths, .trash, ["~/notes"]),
            rule("Archived", .claudeArchived, .trash, ["~/records/*/*"]), rule("Later", .paths, .rm, ["~/later"]),
        ], terminalOnly: [], source: .remote)
    }

    /// A provider for `home` that calls `moving` with the name of each thing that is about to go to
    /// the Trash, on the clean's own thread.
    static func interruptedProvider(_ home: String, moving: @escaping @Sendable (_ name: String, _ provider: CleanDevMacProvider) -> Void) -> CleanDevMacProvider {
        let box = ResultBox<CleanDevMacProvider>()
        @Sendable func move(_ path: String, to destination: String) throws {
            if let provider = box.value { moving((path as NSString).lastPathComponent, provider) }
            try CleanDevMacEngine.move(path, to: destination)
        }
        var environment = CleanDevMacProvider.Environment(
            home: home, bundledRules: nil, processEnvironment: [:], fetchRemoteRules: { $0(interruptedRules) },
            moveToTrash: { try move($0.path, to: home + "/.Trash/" + $0.lastPathComponent) }, git: nil
        )
        environment.moveSessionFile = { try move($0, to: $1) }
        let provider = CleanDevMacProvider(environment: environment)
        box.value = provider
        return provider
    }

    /// The child: a clean of `home` as the window starts it, that stands still in the middle of the
    /// second session until it is told to stop.
    static func runCleanUntilKilled(home: String) -> Never {
        let provider = interruptedProvider(home) { name, provider in
            guard name == (interruptedSession(2)[1] as NSString).lastPathComponent else { return }
            FileHandle.standardOutput.write(Data("half way\n".utf8))
            let deadline = Date().addingTimeInterval(20)
            while !provider.isStopping, Date() < deadline { usleep(5_000) }
        }
        func wait(_ phase: CleanDevMacProvider.Phase) {
            let deadline = Date().addingTimeInterval(20)
            while provider.snapshot.phase != phase, Date() < deadline { usleep(5_000) }
        }
        provider.startScan()
        wait(.ready)
        provider.clean(Set(provider.snapshot.entries.map(\.id)))
        wait(.finished)
        // The signal ends it, once the clean has stopped.
        sleep(20)
        exit(3)
    }

    /// What a crash, a quit and a SIGTERM in the middle of a clean leave behind: the log up to there,
    /// with the way back for what it moved, and every archived session in one piece. Up to 1.4.5 the
    /// log was written once, at the end, and a quit cut a session in two.
    static func testCleanDevMacInterruptedCleans() {
        print("Testing CleanDevMac interrupted cleans...")
        let fm = FileManager.default
        let root = NSTemporaryDirectory() + "lightspot-cdm-interrupted-\(getpid())"
        try? fm.removeItem(atPath: root)
        defer { try? fm.removeItem(atPath: root) }

        /// A home of its own, its provider, and its rows in the order of the rules.
        func place(_ name: String, moving: @escaping @Sendable (_ name: String, _ provider: CleanDevMacProvider) -> Void = { _, _ in })
            -> (home: String, provider: CleanDevMacProvider, rows: [CleanDevMacProvider.Entry]) {
            let home = root + "/" + name
            makeInterruptedHome(home)
            let provider = interruptedProvider(home, moving: moving)
            return (home, provider, provider.scanEntries(interruptedRules).entries.sorted { $0.id < $1.id })
        }
        /// Where each of the three sessions is.
        func sessions(_ home: String) -> [String] {
            (1...3).map { n in
                let files = interruptedSession(n)
                let folders = trashItems(home).map { home + "/.Trash/" + $0 + "/" }
                let here = files.filter { fm.fileExists(atPath: home + "/" + $0) }.count
                let gone = files.filter { file in folders.contains { fm.fileExists(atPath: $0 + file) } }.count
                return (here, gone) == (3, 0) ? "in place" : (here, gone) == (0, 3) ? "in the Trash" : "in two halves"
            }
        }
        /// A log's lines, without its rules and dates.
        func lines(_ log: String?) -> [String] {
            (log ?? "").components(separatedBy: "\n").filter { !$0.isEmpty && !$0.hasPrefix("====") }.map { line in
                ["CleanDevMac run (Lightspot)", "Finished", "Stopped by a quit"].first { line.hasPrefix($0 + ": ") } ?? line
            }
        }
        func wayBack(_ home: String) -> [String] {
            let folder = trashItems(home).first { $0.hasPrefix("Archived") } ?? "none"
            return ["  to undo, with Claude quit: cd ~/.Trash/\"\(folder)\" && pax -rwk -pe . ~",
                    "  if that says \"Operation not permitted\", drag that folder from the Trash to your home folder in Finder, then: cd ~/\"\(folder)\" && pax -rwk -pe . ~"]
        }
        func trashed(_ count: Int, _ home: String) -> String {
            "  trashed: \(count) of 3 sessions, in ~/.Trash/\(trashItems(home).first { $0.hasPrefix("Archived") } ?? "none")"
        }
        let start = ["CleanDevMac run (Lightspot)", "▸ Caches", "  deleted: ~/cache-a", "  deleted: ~/cache-b", "▸ Notes"]
        let transcript = (interruptedSession(2)[1] as NSString).lastPathComponent, record = (interruptedSession(2)[2] as NSString).lastPathComponent

        // 1. The log, as the clean goes.
        let seen = ResultBox<[String]>()
        let whole = place("whole") { _, provider in seen.value = (seen.value ?? []) + [cleanLog(provider.environment.home)] }
        _ = whole.provider.performClean(whole.rows)
        assertEqual(seen.value?.count, 10, "The notes, and three files of each session")
        assertEqual(lines(seen.value?.first), start, "What is gone is in the log before the next thing goes")
        assertEqual(lines(seen.value?.dropFirst().first), start + ["  trashed: ~/notes", "▸ Archived"] + wayBack(whole.home),
                    "...and the way back before the first file of a session does")
        let complete = start + ["  trashed: ~/notes", "▸ Archived"] + wayBack(whole.home) + [trashed(3, whole.home), "▸ Later", "  deleted: ~/later", "Finished"]
        assertEqual(lines(cleanLog(whole.home)), complete, "The whole of it, in the order it happened")

        // 2. A crash, or a forced quit, in the middle of the second session: its transcript is in the
        //    Trash, its record is not.
        let crashed = root + "/crashed"
        let crash = place("crash") { name, provider in
            if name == record { try? FileManager.default.copyItem(atPath: provider.environment.home, toPath: crashed) }
        }
        let crashBefore = homeSnapshot(crash.home)
        _ = crash.provider.performClean(crash.rows.filter { $0.rule.kind == .claudeArchived })
        assertEqual(sessions(crashed), ["in the Trash", "in two halves", "in place"], "Premise: that is where it ended")
        assertEqual(runLoggedUndo(crashed), 0, "The log has the command already")
        assertEqual(homeSnapshot(crashed), crashBefore, "...and it brings back the session in two halves as well")

        // 3. A quit there waits for the session in hand and for the log's last line, for nothing more.
        let atQuit = ResultBox<String>()
        let hasQuit = DispatchSemaphore(value: 0)
        let quit = place("quit") { name, provider in
            guard name == transcript else { return }
            Thread.detachNewThread {
                provider.stopCleaning(within: 30)
                atQuit.value = cleanLog(provider.environment.home)
                hasQuit.signal()
            }
            let deadline = Date().addingTimeInterval(10)
            while !provider.isStopping, Date() < deadline { usleep(1_000) }
        }
        let quitBefore = homeSnapshot(quit.home).filter { !["cache-a", "cache-b", "notes"].contains(($0.key as NSString).pathComponents[0]) }
        let quitReceipt = quit.provider.performClean(quit.rows)
        assertTrue(hasQuit.wait(timeout: .now() + 15) == .success, "The quit goes on as soon as the clean has stopped, not when its time is up")
        assertEqual(sessions(quit.home), ["in the Trash", "in the Trash", "in place"], "The session in hand goes whole, and no other after it")
        assertTrue(fm.fileExists(atPath: quit.home + "/later/blob"), "...nor the next row")
        assertEqual(lines(cleanLog(quit.home)), start + ["  trashed: ~/notes", "▸ Archived"] + wayBack(quit.home)
            + [trashed(2, quit.home), "  stopped: 1 still in place", "Stopped by a quit"], "The log says how far it got")
        assertEqual(atQuit.value, cleanLog(quit.home), "...and is complete before the app goes")
        assertEqual(quitReceipt.removedCount, 9, "So is the receipt")
        assertEqual(quitReceipt.problems, [], "...which calls nothing a problem")
        assertEqual(runLoggedUndo(quit.home), 0, "The way back runs")
        assertEqual(homeSnapshot(quit.home), quitBefore, "...and brings both sessions back")

        // 4. Any other step it cuts short: a big cache can take minutes to delete. Asked from the step
        //    itself, a quit that waited for it would take its whole limit. Before the sessions, and after.
        for order in [[0, 1, 2, 3], [2, 1, 3]] {
            let cutLog = ResultBox<String>(), took = ResultBox<TimeInterval>()
            let cut = place("cut-\(order[0])") { name, provider in
                guard name == "notes" else { return }
                let began = Date()
                provider.stopCleaning(within: 5)
                took.value = Date().timeIntervalSince(began)
                cutLog.value = cleanLog(provider.environment.home)
            }
            _ = cut.provider.performClean(order.map { cut.rows[$0] })
            assertTrue((took.value ?? 99) < 5, "A quit waits for no other step")
            let before = order[0] == 0 ? start : ["CleanDevMac run (Lightspot)", "▸ Archived"] + wayBack(cut.home) + [trashed(3, cut.home), "▸ Notes"]
            assertEqual(lines(cutLog.value), before + ["  stopped while moving to the Trash: ~/notes", "Stopped by a quit"], "...which the log names")
            assertEqual(cleanLog(cut.home), cutLog.value, "...as its last word")
            assertEqual(sessions(cut.home), Array(repeating: order[0] == 0 ? "in place" : "in the Trash", count: 3), "...and no session begins after it")
            assertTrue(fm.fileExists(atPath: cut.home + "/later/blob"), "...nor anything else")
        }
        let between = place("between")
        _ = between.provider.performClean(between.rows) { done in if done == 1 { between.provider.stopCleaning() } }
        assertEqual(lines(cleanLog(between.home)), Array(start.prefix(3)) + ["Stopped by a quit"], "Between two steps there is nothing to name")
        assertTrue(fm.fileExists(atPath: between.home + "/cache-b/blob"), "...and the next one doesn't begin")

        // 5. A session that takes longer than a quit can wait still goes whole if the app lives on.
        let late = place("late") { name, provider in if name == transcript { provider.stopCleaning(within: 0.05) } }
        _ = late.provider.performClean(late.rows)
        assertEqual(sessions(late.home), ["in the Trash", "in the Trash", "in place"], "A quit waits only so long, and the session goes on")
        assertEqual(lines(cleanLog(late.home)).suffix(3), [trashed(2, late.home), "  stopped: 1 still in place", "Stopped by a quit"], "...as the log says")
        // The last thing there was to do: that clean is finished, not stopped.
        let last = place("last") { name, provider in
            if name == (interruptedSession(3)[1] as NSString).lastPathComponent { provider.stopCleaning(within: 0.05) }
        }
        _ = last.provider.performClean(last.rows.filter { $0.rule.kind == .claudeArchived })
        assertEqual(lines(cleanLog(last.home)).suffix(2), [trashed(3, last.home), "Finished"], "With everything done, the log doesn't say it was stopped")

        // 6. With nothing running a quit waits for nothing, and no clean begins after it.
        let over = place("over")
        let overBefore = homeSnapshot(over.home)
        over.provider.stopCleaning()
        let nothing = over.provider.performClean(over.rows)
        assertEqual(homeSnapshot(over.home), overBefore, "After a quit no clean begins")
        assertTrue(nothing.removedCount == 0 && cleanLog(over.home).isEmpty, "...and the log has no word of one")

        // 7. A log that can't be written at first, as on a full disk, has it all once it can...
        let full = place("full") { name, provider in if name == "notes" { chmod(provider.environment.home + "/.cleandevmac", 0o700) } }
        mkdir(full.home + "/.cleandevmac", 0o500)
        _ = full.provider.performClean(full.rows)
        assertEqual(lines(cleanLog(full.home)).count, complete.count, "Nothing is missing from a log there was no room for at first")
        assertEqual(lines(cleanLog(full.home)).prefix(5), start.prefix(5), "...from its beginning")
        // ...and so has one that cdm cuts down meanwhile, which puts a new file in its place.
        let shared = place("shared") { name, provider in
            guard name == "notes" else { return }
            let log = CleanDevMacEngine.logURL(home: provider.environment.home)
            try? Data((cleanLog(provider.environment.home) + "cdm's own line\n").utf8).write(to: log, options: .atomic)
        }
        _ = shared.provider.performClean(shared.rows)
        assertEqual(lines(cleanLog(shared.home)).prefix(7), (start + ["cdm's own line", "  trashed: ~/notes"]).prefix(7), "Each line goes to the end of the log that is there")

        // 8. SIGTERM, which is how install.sh stops the copy that runs, is a quit as well.
        let killed = root + "/killed"
        makeInterruptedHome(killed)
        let child = HolderProcess(arguments: ["--clean-until-killed", killed])
        assertTrue(child.waitFor("half way"), "The child is in the middle of the second session")
        kill(child.pid, SIGTERM)
        child.process.waitUntilExit()
        assertTrue(child.process.terminationReason == .uncaughtSignal && child.process.terminationStatus == SIGTERM, "SIGTERM still ends the app")
        assertEqual(sessions(killed), ["in the Trash", "in the Trash", "in place"], "...after the session in hand")
        assertEqual(lines(cleanLog(killed)).suffix(3), [trashed(2, killed), "  stopped: 1 still in place", "Stopped by a quit"], "...and the log's last line")

        // 9. AppMain.swift, which no runner can compile in, asks for all this on every quit.
        let app = (try? String(contentsOfFile: "Sources/Lightspot/AppMain.swift", encoding: .utf8)) ?? ""
        assertTrue(app.range(of: #"func applicationShouldTerminate\([^{]*\{\s*CleanDevMacProvider\.shared\.stopCleaning\(\)\s*return \.terminateNow"#,
                             options: .regularExpression) != nil, "The app stops a clean before it quits")

        print("✅ CleanDevMac interrupted cleans passed all tests!\n")
    }

    // MARK: - Test 38: Installers for setup-zsh, MacStats and setup-zsh's dev tools menu

    /// Exit status of `shell -n -c script`: whether it parses, without running it.
    static func parses(_ script: String, shell: String = "/bin/sh") -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-n", "-c", script]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    static func testToolInstallers() {
        print("Testing ToolInstallersProvider...")
        let installers = ToolInstallersProvider.installers
        assertEqual(installers.map(\.id), ToolInstaller.ID.allCases, "One row per tool, in order")
        assertEqual(Set(installers.map(\.script)).count, installers.count, "Each row has its own action")
        assertEqual(Set(installers.map(\.resultID)).count, installers.count, "Each row has its own ID")
        for installer in installers {
            assertEqual(ToolInstallersProvider.installer(forScript: installer.script), installer, "\(installer.title) is found by its action")
            assertTrue(!QuickActionsProvider.requiresAdministratorPrivileges(script: installer.script), "\(installer.title) never asks for admin")
            assertTrue(installer.repository.absoluteString.hasPrefix("https://github.com/openhoangnc/"), "\(installer.title) links its repository")
            assertEqual(SearchHistoryManager.persistableSubtitle(itemId: installer.resultID, subtitle: "Installed · live"), installer.summary,
                        "Search history keeps \(installer.title)'s description, not its install state")
        }
        assertTrue(ToolInstallersProvider.installer(forScript: "internal:install:nothing") == nil, "An unknown installer is not run")

        // The commands each tool's README gives, over HTTPS from the author's repositories.
        let none = ToolInstallState()
        let both = ToolInstallState(setupZsh: true, macStats: true)
        let setupZsh = ToolInstallersProvider.installer(.setupZsh)
        let macStats = ToolInstallersProvider.installer(.macStats)
        let devTools = ToolInstallersProvider.installer(.devTools)
        assertEqual(ToolInstallersProvider.command(for: setupZsh, state: none),
                    "curl -fsSL https://raw.githubusercontent.com/openhoangnc/setup-zsh/main/setup.sh | bash && exec zsh -l",
                    "setup-zsh runs its setup, then starts a zsh that loads it")
        assertEqual(ToolInstallersProvider.command(for: setupZsh, state: both), ToolInstallersProvider.command(for: setupZsh, state: none),
                    "Updating setup-zsh is running its setup again")
        assertEqual(ToolInstallersProvider.command(for: macStats, state: none),
                    "curl -fsSL https://raw.githubusercontent.com/openhoangnc/mac-stats/main/install.sh | bash", "MacStats runs its install.sh")
        assertEqual(ToolInstallersProvider.command(for: devTools, state: both), "~/.zsh/setup-zsh/bin/install-dev-tool",
                    "With setup-zsh, the dev tools menu runs as a file, so it reads keys from the terminal")
        let devFirst = ToolInstallersProvider.command(for: devTools, state: none)
        assertTrue(devFirst.hasPrefix(ToolInstallersProvider.command(for: setupZsh, state: none).replacingOccurrences(of: " && exec zsh -l", with: "")),
                   "Without setup-zsh, the dev tools menu installs it first")
        assertTrue(devFirst.contains("exec zsh -lic '~/.zsh/setup-zsh/bin/install-dev-tool; exec zsh -l'"), "...then opens the menu in a zsh that has it")
        for state in [none, both] {
            for installer in installers {
                let command = ToolInstallersProvider.command(for: installer, state: state)
                assertTrue(parses(command, shell: "/bin/zsh"), "\(installer.title)'s command parses in zsh: \(command)")
                assertTrue(!command.contains("http://"), "\(installer.title) downloads over HTTPS only")
            }
        }

        // What is installed is read off the disk, in the background, never on the keystroke path.
        let fm = FileManager.default
        let home = NSTemporaryDirectory() + "lightspot-installers-\(getpid())"
        try? fm.removeItem(atPath: home)
        try? fm.createDirectory(atPath: home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: home) }
        assertTrue(!ToolInstallersProvider.readInstallState(home: home).setupZsh, "No setup-zsh in an empty home")
        let menu = ToolInstallersProvider.devToolPath(home: home)
        try? fm.createDirectory(atPath: (menu as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        fm.createFile(atPath: menu, contents: Data("#!/bin/bash\n".utf8), attributes: [.posixPermissions: 0o755])
        assertTrue(ToolInstallersProvider.readInstallState(home: home).setupZsh, "setup-zsh is installed once its dev tools menu is")
        let macStatsInstalled = fm.fileExists(atPath: ToolInstallersProvider.macStatsPath)
            || NSWorkspace.shared.urlForApplication(withBundleIdentifier: ToolInstallersProvider.macStatsBundleID) != nil
        assertEqual(ToolInstallersProvider.readInstallState(home: home).macStats, macStatsInstalled, "MacStats is found where macOS finds it")
        let provider = ToolInstallersProvider(home: home)
        assertEqual(provider.installState, ToolInstallState(), "The first read returns at once, before the disk has answered")
        let deadline = Date().addingTimeInterval(5)
        while !provider.installState.setupZsh && Date() < deadline { usleep(10_000) }
        assertTrue(provider.installState.setupZsh, "...and the background read lands")

        // The rows.
        assertTrue(ToolInstallersProvider.subtitle(for: setupZsh, state: none).contains("↵ Install in Terminal"), "Not installed: offers the install")
        assertTrue(ToolInstallersProvider.subtitle(for: setupZsh, state: both).hasPrefix("Installed"), "Installed: says so")
        assertTrue(ToolInstallersProvider.subtitle(for: macStats, state: both).hasPrefix("Installed"), "MacStats installed: says so")
        assertTrue(ToolInstallersProvider.subtitle(for: devTools, state: none).hasPrefix("Comes with setup-zsh"), "The menu says it needs setup-zsh")
        func top(_ query: String) -> SearchResult? { provider.search(SearchQuery(query)).max { $0.score < $1.score } }
        assertEqual(top("setup-zsh")?.id, setupZsh.resultID, "'setup-zsh' finds its installer")
        assertEqual(top("macstats")?.id, macStats.resultID, "'macstats' finds its installer")
        assertEqual(top("install go")?.id, devTools.resultID, "'install go' finds the dev tools menu")
        assertEqual(top("install node")?.id, devTools.resultID, "'install node' finds the dev tools menu")
        assertEqual(Set(provider.search(SearchQuery("install")).map(\.id)), Set(installers.map(\.resultID)), "'install' lists all three")
        if case .runQuickAction(let script, let usesOsascript) = top("setup-zsh")?.action {
            assertEqual(script, setupZsh.script, "The row's action is its installer's sentinel")
            assertTrue(!usesOsascript, "...run by Lightspot, not as AppleScript")
        } else {
            assertTrue(false, "The installer row is a quick action")
        }
        assertTrue(provider.search(SearchQuery("zzqx")).isEmpty, "Unrelated queries find no installer")

        print("✅ ToolInstallersProvider passed all tests!\n")
    }

    // MARK: - Test 39: macOS tweaks

    /// Cleanups that must run even when an assertion ends the run (`exit(1)` skips every
    /// `defer`): registered here and run once at exit, newest first. The first one registered,
    /// so the last to run, sweeps this run's own fixture folders out of $TMPDIR.
    nonisolated(unsafe) static var exitCleanups: [() -> Void] = []

    static func atExit(_ cleanup: @escaping () -> Void) {
        if exitCleanups.isEmpty { atexit { TestRunner.runExitCleanups() } }
        exitCleanups.append(cleanup)
    }

    static func runExitCleanups() {
        let cleanups = exitCleanups
        exitCleanups = []
        for cleanup in cleanups.reversed() { cleanup() }
    }

    /// This run's fixture folders: `lightspot-…` in $TMPDIR whose name holds this process's id as
    /// one of its dash-separated parts. Another run's, with another id, stay.
    static func sweepFixtures() {
        let tmp = NSTemporaryDirectory()
        let pid = String(getpid())
        for name in (try? FileManager.default.contentsOfDirectory(atPath: tmp)) ?? []
        where name.hasPrefix("lightspot-") && name.split(separator: "-").contains(where: { $0 == pid }) {
            let path = (tmp as NSString).appendingPathComponent(name)
            // A fixture may have taken its own permissions away (a denied folder): give them back first.
            _ = CleanDevMacEngine.run("/bin/chmod", ["-R", "u+rwx", path], timeout: 30)
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    /// testMacTweaks' scratch domain, this run's own (`com.lightspot.test.tweaks.<run id>`): runs
    /// can overlap, and none may write to another's. Letters, digits, dots and one dash, since the
    /// toggle scripts take the domain unquoted.
    static let tweaksScratchDomain = "com.lightspot.test.tweaks.\(getpid())-\(UUID().uuidString.prefix(8).lowercased())"

    /// Removes it through cfprefsd (`defaults delete`), then its file. Safe to run twice.
    static func removeTweaksScratchDomain() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        process.arguments = ["delete", tweaksScratchDomain]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        if (try? process.run()) != nil { process.waitUntilExit() }
        try? FileManager.default.removeItem(atPath: NSHomeDirectory() + "/Library/Preferences/\(tweaksScratchDomain).plist")
    }

    static func testMacTweaks() {
        print("Testing MacTweaks...")
        let all = QuickActionsProvider.defaultActions
        for tweak in MacTweaks.actions {
            assertTrue(all.contains { $0.id == tweak.id }, "\(tweak.name) is a quick action")
            assertTrue(!tweak.requiresAdmin && !QuickActionsProvider.requiresAdministratorPrivileges(script: tweak.script),
                       "\(tweak.name) needs no administrator password")
            if !tweak.usesOsascript && !tweak.script.hasPrefix("internal:") {
                assertTrue(parses(tweak.script), "\(tweak.name) parses: \(tweak.script)")
            }
        }
        assertEqual(Set(all.map(\.id)).count, all.count, "Quick action IDs are unique")
        // Clear Dock Icons saves the icons first, and Restore Dock Icons puts them back (phase 3).
        assertEqual(MacTweaks.actions.first { $0.name == "Clear Dock Icons" }?.script, MacTweaksDock.clearScript,
                    "Clear Dock Icons is an internal action that backs up first")
        assertEqual(MacTweaks.actions.first { $0.name == "Restore Dock Icons" }?.script, MacTweaksDock.restoreScript,
                    "...and Restore Dock Icons puts the icons back")

        // The toggles, run for real against a scratch domain of this run's own: never the user's
        // settings, and never another run's (runs can overlap). Removed at the end, and at exit
        // too: an assertion that fails exits at once.
        let domain = tweaksScratchDomain
        atExit { removeTweaksScratchDomain() }
        @discardableResult
        func sh(_ script: String) -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", script]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            try? process.run()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            return output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func read(_ key: String) -> String { sh("defaults read \(domain) \(key) 2>/dev/null") }
        defer { removeTweaksScratchDomain() }

        let offByDefault = MacTweaks.toggleScript(domain: domain, keys: ["Shown"], defaultValue: false)
        sh(offByDefault)
        assertEqual(read("Shown"), "1", "Unset and off by default: the first toggle turns it on")
        sh(offByDefault)
        assertEqual(read("Shown"), "0", "...and the next turns it off")

        let onByDefault = MacTweaks.toggleScript(domain: domain, keys: ["Enabled"], defaultValue: true)
        sh(onByDefault)
        assertEqual(read("Enabled"), "0", "Unset and on by default: the first toggle turns it off")
        sh(onByDefault)
        assertEqual(read("Enabled"), "1", "...and the next turns it back on")

        sh("defaults write \(domain) Typed -string YES")
        sh(MacTweaks.toggleScript(domain: domain, keys: ["Typed"], defaultValue: false))
        assertEqual(read("Typed"), "0", "A YES written as a string counts as on")

        let pair = MacTweaks.toggleScript(domain: domain, keys: ["Quotes", "Dashes"], defaultValue: true)
        sh(pair)
        assertEqual([read("Quotes"), read("Dashes")], ["0", "0"], "Paired keys turn off together")
        sh("defaults write \(domain) Dashes -bool true")
        sh(pair)
        assertEqual([read("Quotes"), read("Dashes")], ["1", "1"], "...and follow the first key's state back on")

        let instant = MacTweaks.instantDockScript(domain: domain, restart: nil)
        sh(instant)
        assertEqual([read("autohide-delay"), read("autohide-time-modifier")], ["0", "0.15"], "Instant auto-hide sets the delay and the slide")
        sh(instant)
        assertEqual([read("autohide-delay"), read("autohide-time-modifier")], ["", ""], "...and toggling it back hands both to macOS")
        assertTrue(MacTweaks.instantDockScript().hasSuffix("; killall Dock"), "The real one restarts the Dock")

        // Finding them, without taking over the words other actions own.
        let quick = QuickActionsProvider.shared
        for (query, title) in [("clear dock", "Clear Dock Icons"), ("hidden files", "Toggle Hidden Files in Finder"),
                               ("file extensions", "Toggle File Extensions in Finder"), ("smart quotes", "Toggle Smart Quotes & Dashes"),
                               ("key repeat", "Toggle Press-and-Hold Accents"), ("ds_store", "Toggle .DS_Store on Network & USB Drives"),
                               ("restart finder", "Restart Finder"), ("instant dock", "Toggle Instant Dock Auto-Hide"),
                               ("desktop", "Show Desktop"), ("screenshot", "Take Screenshot")] {
            assertEqual(quick.search(SearchQuery(query)).first?.title, title, "'\(query)' finds \(title)")
        }

        print("✅ MacTweaks passed all tests!\n")
    }

    // MARK: - Test 40: cdm's repo scan — cdm's own fixtures, plus Lightspot's guards

    static func testCleanDevMacRepoScan() {
        print("Testing CleanDevMac repo scan...")
        guard let git = CleanDevMacProjects.gitExecutable() else {
            print("⚠️ No git: skipping the repo scan tests, as cdm's suite does.\n")
            return
        }
        // The fixtures' own repos decide what is ignored, not the developer's global
        // excludes file: that is what cdm's tests get from their sandboxed HOME.
        setenv("GIT_CONFIG_GLOBAL", "/dev/null", 1)
        setenv("GIT_CONFIG_NOSYSTEM", "1", 1)
        defer {
            unsetenv("GIT_CONFIG_GLOBAL")
            unsetenv("GIT_CONFIG_NOSYSTEM")
        }
        let fm = FileManager.default
        let home = NSTemporaryDirectory() + "lightspot-repos-\(getpid())"
        try? fm.removeItem(atPath: home)
        try? fm.createDirectory(atPath: home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: home) }

        func run(_ arguments: [String], in folder: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: git)
            process.arguments = arguments
            process.currentDirectoryURL = URL(fileURLWithPath: folder)
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
            process.waitUntilExit()
        }
        func file(_ path: String, _ text: String = "x") {
            try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            fm.createFile(atPath: path, contents: Data(text.utf8))
        }
        func repo(_ path: String, ignoring: [String]) {
            try? fm.createDirectory(atPath: path, withIntermediateDirectories: true)
            run(["init", "-q"], in: path)
            file(path + "/.gitignore", ignoring.joined(separator: "\n") + "\n")
        }
        func commitAll(_ path: String) {
            run(["add", "-A"], in: path)
            run(["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "init"], in: path)
        }
        func rules(dirs: [String], gitignore: Bool = false, groups: [String] = []) -> CleanDevMacProjectRules {
            var rules = CleanDevMacProjectRules()
            rules.roots = ["~"]
            rules.maxDepth = 6
            rules.groups = groups
            rules.dirs = dirs.map { CleanDevMacProjectRules.JunkName(name: $0, method: .rm) }
            rules.gitignoreMethod = gitignore ? .trash : nil
            return rules
        }
        func offered(_ rules: CleanDevMacProjectRules) -> [CleanDevMacProjects.Project] {
            CleanDevMacProjects.scan(rules, home: home, git: git).projects
        }
        func paths(_ projects: [CleanDevMacProjects.Project]) -> Set<String> {
            Set(projects.flatMap(\.paths))
        }

        // 1. cdm's ignored proof: a name match only nominates, git decides.
        let a = home + "/code/repoA"            // dist ignored; build tracked; out untracked but not ignored
        repo(a, ignoring: ["dist"])
        file(a + "/dist/bundle.js"); file(a + "/build/release.sh"); file(a + "/out/generated.txt")
        commitAll(a)
        let b = home + "/code/repoB"            // dist ignore-listed but holding a tracked file
        repo(b, ignoring: ["dist", "node_modules"])
        file(b + "/dist/committed.js"); file(b + "/node_modules/pkg.js")
        run(["add", "-A"], in: b); run(["add", "-f", "dist/committed.js"], in: b)
        commitAll(b)
        let c = home + "/code/repoC"            // a candidate under a wholly ignored folder
        repo(c, ignoring: ["tmpstuff"])
        file(c + "/tmpstuff/dist/x.js")
        commitAll(c)
        file(home + "/notarepo/node_modules/pkg.js")
        let e = home + "/code/repoE"            // an outer repo ignoring a nested checkout
        repo(e, ignoring: ["node_modules", "inner"])
        file(e + "/node_modules/pkg.js"); file(e + "/inner/build/release.sh")
        run(["init", "-q"], in: e + "/inner")
        commitAll(e + "/inner")
        commitAll(e)
        let proof = paths(offered(rules(dirs: ["node_modules", "dist", "build", "out"])))
        assertEqual(proof, [a + "/dist", b + "/node_modules", c + "/tmpstuff/dist", e + "/node_modules"],
                    "Exactly the four proven items: no tracked build/, unignored out/, committed dist/, stray node_modules or nested build/")

        // 2. cdm's grouping: a named group root is one row, counting its repos; others keep theirs.
        for name in ["aaaaaaaa-1111", "bbbbbbbb-2222"] {
            repo(home + "/store/" + name, ignoring: ["node_modules", "dist"])
            file(home + "/store/\(name)/node_modules/pkg.js")
        }
        file(home + "/store/aaaaaaaa-1111/dist/x.js")
        for name in ["projA", "projB"] {
            repo(home + "/work/" + name, ignoring: ["node_modules", "dist"])
            file(home + "/work/\(name)/node_modules/pkg.js")
        }
        let grouped = offered(rules(dirs: ["node_modules", "dist"], groups: ["~/store"]))
        let store = grouped.first { $0.key == home + "/store" }
        assertEqual(store?.paths.count, 3, "Every item under the group root lands in its one row")
        assertTrue(store?.summary.hasPrefix("2 repos · ") == true, "...which counts repos, not items")
        let projA = grouped.first { $0.key == home + "/work/projA" }
        assertTrue(projA != nil && grouped.contains { $0.key == home + "/work/projB" }, "Sibling repos not named as a group keep their own rows")
        assertEqual(projA?.summary, "node_modules", "...with no repo count")
        assertTrue(grouped.map(\.key) == grouped.map(\.key).sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }, "Rows come in byte order")

        // 3. cdm's .env* exception, with the git-ignored pass on.
        let env = home + "/proj"
        repo(env, ignoring: [".env", ".env.*", ".envrc", "*.log", "secret.conf"])
        for name in [".env", ".env.local", ".env.production", ".envrc", "debug.log", "secret.conf"] { file(env + "/" + name) }
        let gitignored = offered(rules(dirs: [], gitignore: true))
        let envRow = gitignored.first { $0.key == env }
        assertTrue(!paths(gitignored).contains { ($0 as NSString).lastPathComponent.hasPrefix(".env") }, "No .env* file is ever offered")
        assertEqual(Set(envRow?.paths ?? []), [env + "/debug.log", env + "/secret.conf"], "...while the rest of what git ignores is")
        assertEqual(Set(envRow?.methods ?? []), [.trash], "...and goes to the Trash")

        // cdm's .claude/settings.local.json exception (its tests/test_claude_settings.sh). git
        // lists a folder whose whole content is ignored beside what is in it, and a folder
        // ignored by name alone, so each case pins a repo's whole offer, not the file's path.
        let local = ".claude/settings.local.json"
        let settingsRepos = home + "/settings"
        func settingsRepo(_ name: String, ignoring: [String], holding files: [String]) {
            repo(settingsRepos + "/" + name, ignoring: ignoring)
            for path in files { file(settingsRepos + "/\(name)/" + path) }
        }
        settingsRepo("alone", ignoring: ["**/" + local, "*.log"], holding: [local, "debug.log"])
        settingsRepo("shared", ignoring: ["**/" + local, "*.log"], holding: [local, ".claude/settings.json", "debug.log"])
        settingsRepo("sub", ignoring: ["**/" + local, "*.log"], holding: ["pkg/" + local, "pkg/debug.log"])
        settingsRepo("whole", ignoring: [".claude/"], holding: [local, ".claude/worktrees/w/f", ".claude/.hidden/f"])
        settingsRepo("wholesub", ignoring: [".claude/", "*.log"], holding: ["pkg/" + local, "pkg/.claude/plans/p.md", "pkg/debug.log"])
        settingsRepo("without", ignoring: [".claude/"], holding: [".claude/worktrees/w/f"])
        file(home + "/dotfiles/claude/settings.local.json")     // a linked .claude, kept in no repo
        file(home + "/dotfiles/claude/agent.md")
        settingsRepo("linked", ignoring: [".claude", "*.log"], holding: ["debug.log"])
        try? fm.createSymbolicLink(atPath: settingsRepos + "/linked/.claude", withDestinationPath: home + "/dotfiles/claude")
        settingsRepo("named", ignoring: ["**/" + local, "node_modules/"], holding: ["build/" + local, "node_modules/m.js"])
        settingsRepo("other", ignoring: ["settings.local.json"], holding: ["conf/settings.local.json", "conf/kept.txt"])
        settingsRepo("envsub", ignoring: [".env", "*.log"], holding: ["pkg/.env", "pkg/debug.log"])
        var settingsRules = rules(dirs: ["node_modules", "build"], gitignore: true)
        settingsRules.prune = [".claude"]
        let settingsOffer = offered(settingsRules).filter { $0.key.hasPrefix(settingsRepos + "/") }
        let taken = settingsOffer.flatMap(\.paths).filter { path in
            path.hasSuffix("/" + local)
                || !CleanDevMacEngine.output(of: "/usr/bin/find", ["-L", path, "-path", "*/" + local], timeout: 60).isEmpty
        }
        assertEqual(taken, [], "Nothing offered is, or holds, a .claude/settings.local.json")
        for (name, expected, message) in [
            ("alone", ["debug.log"], "Alone in .claude: the folder is not offered either"),
            ("shared", ["debug.log"], "Beside a shared settings.json: not offered"),
            ("sub", ["pkg/debug.log"], "In a subfolder: no folder above it is offered"),
            ("whole", [".claude/.hidden", ".claude/worktrees"], ".claude ignored whole: the rest of it is offered, not the folder"),
            ("wholesub", ["pkg/.claude/plans", "pkg/debug.log"], "...and no folder above it"),
            ("without", [".claude"], ".claude without local settings is offered as before"),
            ("linked", ["debug.log"], "A linked .claude: neither the link nor what it leads to"),
            ("named", ["node_modules"], "A build/ listed only for the settings in it is not deleted"),
            ("other", ["conf/settings.local.json"], "A settings.local.json outside .claude is offered"),
            ("envsub", ["pkg/debug.log"], "A folder listed only because of its .env is not offered"),
        ] {
            let root = settingsRepos + "/" + name
            assertEqual(settingsOffer.first { $0.key == root }?.paths.map { String($0.dropFirst(root.count + 1)) }, expected, message)
        }
        try? fm.removeItem(atPath: settingsRepos)
        try? fm.removeItem(atPath: home + "/dotfiles")

        // 4. Lightspot's guards.
        assertTrue(!paths(gitignored).contains(e + "/inner"), "An outer repo ignoring a whole nested checkout cannot offer it")
        let mixed = offered(rules(dirs: ["node_modules"], gitignore: true)).first { $0.key == e }
        assertEqual(mixed?.paths, [e + "/node_modules"], "The outer repo still offers its own junk")
        assertEqual(mixed?.methods, [.rm], "A regenerable folder found by the git-ignored pass is still deleted")
        repo(home + "/Documents/docsrepo", ignoring: ["node_modules"])
        file(home + "/Documents/docsrepo/node_modules/pkg.js")
        repo(home + "/Library/librepo", ignoring: ["node_modules"])
        file(home + "/Library/librepo/node_modules/pkg.js")
        repo(home + "/a/b/c/d/e/deep", ignoring: ["node_modules"])
        file(home + "/a/b/c/d/e/deep/node_modules/pkg.js")
        file(home + "/worktree/.git", "gitdir: /elsewhere")
        file(home + "/worktree/node_modules/pkg.js")
        let walk = CleanDevMacProjects.walk(rules(dirs: ["node_modules"]), home: home)
        assertTrue(!walk.repos.contains { $0.hasPrefix(home + "/Documents") }, "Documents is never entered (no macOS prompt, and cdm refuses it anyway)")
        assertTrue(!walk.repos.contains { $0.hasPrefix(home + "/Library") }, "Library is never entered")
        assertTrue(!walk.repos.contains(home + "/a/b/c/d/e/deep"), "A repo deeper than maxDepth is not reached")
        assertTrue(!walk.repos.contains(home + "/worktree"), "A .git file (a worktree) does not make a repo")
        assertTrue(walk.repos.contains(a) && walk.candidates.contains(b + "/node_modules"), "...while ordinary repos and candidates are found")
        run(["init", "-q"], in: home)
        file(home + "/.gitignore", "notarepo\n")
        let homeRepo = CleanDevMacProjects.walk(rules(dirs: ["node_modules"]), home: home)
        assertTrue(!homeRepo.repos.contains(home), "The home folder is never a project, even with its own .git")
        assertTrue(!paths(offered(rules(dirs: ["node_modules"], gitignore: true))).contains(home + "/notarepo"),
                   "...so a dotfiles repo cannot offer what it ignores")
        try? fm.removeItem(atPath: home + "/.git")
        try? fm.removeItem(atPath: home + "/.gitignore")
        var capped = rules(dirs: ["node_modules", "dist"])
        capped.maxRepos = 1
        assertEqual(CleanDevMacProjects.reposToList(CleanDevMacProjects.walk(capped, home: home), rules: capped).count, 1,
                    "maxRepos caps how many repos git is asked about")

        // 5. In the cleaner: run after every cache scan, added unticked, cleaned per path.
        let trash = home + "/.Trash"
        try? fm.createDirectory(atPath: trash, withIntermediateDirectories: true)
        var ruleSet = CleanDevMacRuleSet(rules: [], terminalOnly: [], source: .remote)
        ruleSet.projects = rules(dirs: ["node_modules"], gitignore: true)
        ruleSet.projects.categoryNames = ["node_modules folders", "Git-ignored files (all repos)"]
        let withProjects = ruleSet
        var environment = CleanDevMacProvider.Environment(
            home: home, bundledRules: nil, processEnvironment: [:],
            fetchRemoteRules: { $0(withProjects) },
            moveToTrash: { url in try FileManager.default.moveItem(atPath: url.path, toPath: trash + "/" + url.lastPathComponent) }
        )
        environment.git = nil
        let noGit = CleanDevMacProvider(environment: environment)
        assertEqual(noGit.scanEntries(withProjects).terminalOnly, ["node_modules folders", "Git-ignored files (all repos)"],
                    "Without git, the repo scan's categories are left to cdm")
        environment.git = git
        let cleaner = CleanDevMacProvider(environment: environment)
        func wait(_ phase: CleanDevMacProvider.Phase, _ provider: CleanDevMacProvider) -> CleanDevMacProvider.Snapshot {
            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline {
                let snapshot = provider.snapshot
                if snapshot.phase == phase { return snapshot }
                usleep(10_000)
            }
            print("❌ FAIL: the cleaner never reached \(phase); it is at \(provider.snapshot.phase)")
            exit(1)
        }
        noGit.startScan()
        let withoutGit = wait(.ready, noGit)
        assertEqual(withoutGit.repos, .unavailable, "Without git there is no repo scan: the scan ends ready with no repo rows")
        cleaner.startScan()
        let scanned = wait(.ready, cleaner)
        guard case .scanned(let repoCount) = scanned.repos else {
            assertTrue(false, "With project rules and git, the repo scan follows the cache scan and reports what it found")
            return
        }
        assertTrue(repoCount >= 9, "Every fixture repo was found (\(repoCount))")
        assertEqual(scanned.generation, 1, "One scan, one generation: the repo rows join without resetting the ticks")
        let envEntry = scanned.entries.first { $0.rule.name == "~/proj" }
        assertEqual(envEntry?.rule.kind, .project, "A repo's row is a project row")
        assertTrue(envEntry?.rule.isDefault == false, "...unticked, as cdm leaves it")
        assertTrue(scanned.entries.allSatisfy { $0.id >= CleanDevMacProvider.projectIDBase }, "Repo rows have IDs of their own")
        let receipt = cleaner.performClean(scanned.entries.filter { $0.rule.name == "~/proj" || $0.rule.name == "~/code/repoE" })
        assertTrue(!fm.fileExists(atPath: e + "/node_modules"), "A regenerable folder is deleted")
        assertTrue(fm.fileExists(atPath: trash + "/debug.log") && !fm.fileExists(atPath: env + "/debug.log"), "Another ignored file goes to the Trash")
        assertTrue(fm.fileExists(atPath: env + "/.env") && fm.fileExists(atPath: e + "/inner/build/release.sh"), "Secrets and nested checkouts are untouched")
        assertTrue(receipt.movedToTrash && receipt.problems.isEmpty, "The receipt says so")
        let log = (try? String(contentsOfFile: home + "/.cleandevmac/clean.log", encoding: .utf8)) ?? ""
        assertTrue(log.contains("▸ ~/proj\n") && log.contains("  trashed: ~/proj/debug.log\n") && log.contains("  deleted: ~/code/repoE/node_modules\n"),
                   "The log records each path's own method")

        cleaner.startScan(force: true)
        let rescanned = wait(.ready, cleaner)
        guard case .scanned = rescanned.repos else {
            assertTrue(false, "A forced rescan scans the repos again")
            return
        }
        assertEqual(rescanned.generation, 2, "...as one more scan, one more generation")
        assertTrue(!rescanned.entries.contains { $0.paths.contains { $0.hasSuffix("/code/repoE/node_modules") } },
                   "...and no row still lists the deleted repoE/node_modules")

        print("✅ CleanDevMac repo scan passed all tests!\n")
    }
}

/// Carries a completion handler's value out to the test waiting on it.
final class ResultBox<Value>: @unchecked Sendable {
    var value: Value?
}

// MARK: - Mac Tweaks: Free Up Space (fakes only: a temp system root and home)

/// A fake Mac for Mac Tweaks: a system root and a home folder in a temp folder, fake
/// `xcode-select`, `simctl` and `tmutil` scripts, and recorders for every program run and
/// every administrator batch. Nothing it hands the engine reaches the real system: the
/// administrator batch runs as this user with /bin/sh, inside the temp folder.
final class MacTweaksFixture: @unchecked Sendable {
    let base: String
    let root: String
    let home: String
    let bin: String
    let developer: String
    private let lock = NSLock()
    private var programs: [String] = []
    private var scripts: [String] = []
    private var foreignPaths: Set<String> = []
    private var stuckPaths: Set<String> = []
    private var apps: Set<String> = []
    private var answer = QuickActionsProvider.PrivilegedRun.ran(status: 0, output: "")
    private var clock = Date()
    private var cdmRules: CleanDevMacRuleSet?
    private var brokenPaths: Set<String> = []
    private var deniedPaths: Set<String> = []
    private var adminHook: (@Sendable () -> Void)?
    private var appQueries = 0

    init(_ name: String) {
        let fm = FileManager.default
        base = NSTemporaryDirectory() + "lightspot-mactweaks-\(name)-\(getpid())"
        try? fm.removeItem(atPath: base)
        root = base + "/root"
        home = base + "/home"
        bin = base + "/bin"
        developer = base + "/Developer"
        for folder in [root + "/Applications", home + "/.Trash", home + "/Library/Caches", bin, developer + "/usr/bin"] {
            try? fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        script(bin + "/xcode-select", """
            #!/bin/sh
            [ "$1" = "-p" ] && [ -f "\(base)/developer-dir" ] || exit 2
            cat "\(base)/developer-dir"
            """)
        script(developer + "/usr/bin/simctl", """
            #!/bin/sh
            case "$1 $2" in
            "list devices") cat "\(base)/simctl-list.json" ;;
            "delete unavailable")
              while IFS= read -r folder; do rm -rf "$folder"; done < "\(base)/simctl-devices.txt"
              printf '{"devices":{}}' > "\(base)/simctl-list.json" ;;
            *) exit 64 ;;
            esac
            """)
        script(bin + "/tmutil", """
            #!/bin/sh
            case "$1" in
            listlocalsnapshotdates)
              [ -f "\(base)/tmutil-fails" ] && exit 1
              echo "Snapshot dates for disk $2:"; cat "\(base)/snapshots.txt" 2>/dev/null ;;
            deletelocalsnapshots)
              grep -v -x -F "$2" "\(base)/snapshots.txt" > "\(base)/snapshots.tmp"
              mv "\(base)/snapshots.tmp" "\(base)/snapshots.txt"
              echo "$2" >> "\(base)/deleted-snapshots.txt" ;;
            *) exit 64 ;;
            esac
            """)
    }

    deinit { try? FileManager.default.removeItem(atPath: base) }

    private func script(_ path: String, _ text: String) {
        FileManager.default.createFile(atPath: path, contents: Data((text + "\n").utf8), attributes: [.posixPermissions: 0o755])
    }

    var environment: MacTweaksProvider.Environment {
        var environment = MacTweaksProvider.Environment(home: home)
        environment.systemRoot = root
        environment.xcodeSelect = bin + "/xcode-select"
        environment.tmutil = bin + "/tmutil"
        environment.ownerOf = { [self] path in isForeign(path) ? 0 : getuid() }
        environment.isAppInstalled = { [self] id in lock.lock(); defer { lock.unlock() }; appQueries += 1; return apps.contains(id) }
        environment.run = { [self] executable, arguments, timeout in
            lock.lock()
            programs.append(([executable] + arguments).joined(separator: " "))
            lock.unlock()
            return CleanDevMacEngine.run(executable, arguments, timeout: timeout)
        }
        environment.moveToTrash = { [self] url in
            if isStuck(url.path) { throw CocoaError(.fileWriteNoPermission) }
            if isBroken(url.path) { throw CocoaError(.fileWriteOutOfSpace) }
            if isDenied(url.path) { throw NSError(domain: NSCocoaErrorDomain, code: 513, userInfo: [NSUnderlyingErrorKey: POSIXError(.EACCES)]) }
            var taken = Set<String>()
            let name = MacTweaksStorage.uniqueTrashName(url.lastPathComponent, in: home + "/.Trash", taken: &taken)
            try FileManager.default.moveItem(atPath: url.path, toPath: home + "/.Trash/" + name)
            // Where it went, as trashItem's resultingItemURL says.
            return URL(fileURLWithPath: home + "/.Trash/" + name)
        }
        environment.runAdmin = { [self] script in
            lock.lock()
            scripts.append(script)
            let answer = self.answer
            let hook = adminHook
            lock.unlock()
            // The world changes while the prompt is up, whatever its answer. A cancelled or
            // refused prompt runs nothing; otherwise the batch runs as this user, as
            // /bin/sh -c runs it as root on either backend.
            hook?()
            guard case .ran = answer else { return answer }
            let run = CleanDevMacEngine.run("/bin/sh", ["-c", script], timeout: 60)
            return .ran(status: run.status, output: run.output)
        }
        environment.cleanDevMacRules = { [self] _ in lock.lock(); defer { lock.unlock() }; return cdmRules }
        environment.now = { [self] in lock.lock(); defer { lock.unlock() }; return clock }
        return environment
    }

    // The fake Mac's state, set by the tests.
    func setForeign(_ paths: Set<String>) { lock.lock(); foreignPaths = paths; lock.unlock() }
    func setStuck(_ paths: Set<String>) { lock.lock(); stuckPaths = paths; lock.unlock() }
    func setInstalledApps(_ ids: Set<String>) { lock.lock(); apps = ids; lock.unlock() }
    /// What the password prompt does: `.ran` runs the batch; `.cancelled` and `.refused` run nothing.
    func setAdminAnswer(_ run: QuickActionsProvider.PrivilegedRun) { lock.lock(); answer = run; lock.unlock() }
    func setCleanDevMacRules(_ rules: CleanDevMacRuleSet?) { lock.lock(); cdmRules = rules; lock.unlock() }
    /// Paths the Trash refuses for a reason other than permission (a full disk).
    func setBroken(_ paths: Set<String>) { lock.lock(); brokenPaths = paths; lock.unlock() }
    /// Paths the Trash refuses with EACCES, a folder's permissions, which root overrides.
    func setDenied(_ paths: Set<String>) { lock.lock(); deniedPaths = paths; lock.unlock() }
    /// Runs after the prompt, whatever its answer, just before the batch would: the world
    /// changing meanwhile.
    func setBeforeAdmin(_ hook: (@Sendable () -> Void)?) { lock.lock(); adminHook = hook; lock.unlock() }
    var launchServicesQueries: Int { lock.lock(); defer { lock.unlock() }; return appQueries }
    func advanceClock(_ seconds: TimeInterval) { lock.lock(); clock = clock.addingTimeInterval(seconds); lock.unlock() }
    private func isForeign(_ path: String) -> Bool { lock.lock(); defer { lock.unlock() }; return foreignPaths.contains(path) }
    private func isStuck(_ path: String) -> Bool { lock.lock(); defer { lock.unlock() }; return stuckPaths.contains(path) }
    private func isBroken(_ path: String) -> Bool { lock.lock(); defer { lock.unlock() }; return brokenPaths.contains(path) }
    private func isDenied(_ path: String) -> Bool { lock.lock(); defer { lock.unlock() }; return deniedPaths.contains(path) }

    var programsRun: [String] { lock.lock(); defer { lock.unlock() }; return programs }
    var adminScripts: [String] { lock.lock(); defer { lock.unlock() }; return scripts }
    func clearRecords() { lock.lock(); programs = []; scripts = []; lock.unlock() }

    @discardableResult
    func make(_ path: String, bytes: Int) -> String {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: path, contents: Data(repeating: 0x61, count: bytes))
        return path
    }

    @discardableResult
    func makeApp(_ path: String, bundleID: String, bytes: Int = 50_000) -> String {
        let plist = try? PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": bundleID], format: .xml, options: 0)
        try? FileManager.default.createDirectory(atPath: path + "/Contents/MacOS", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: path + "/Contents/Info.plist", contents: plist)
        make(path + "/Contents/MacOS/binary", bytes: bytes)
        return path
    }

    func write(_ name: String, _ text: String) {
        FileManager.default.createFile(atPath: base + "/" + name, contents: Data(text.utf8))
    }

    func read(_ name: String) -> String {
        (try? String(contentsOfFile: base + "/" + name, encoding: .utf8)) ?? ""
    }

    func kb(_ path: String) -> Int64 { Int64(CleanDevMacEngine.allocatedKB(path)) * 1024 }
}

extension TestRunner {
    static func runMacTweaksTests() {
        testMacTweaksGate()
        testMacTweaksScan()
        testMacTweaksClean()
        testMacTweaksAdminBatch()
        testMacTweaksWithoutDeveloperTools()
        testMacTweaksProvider()
    }

    // MARK: Test 41: the gate every Free Up Space path passes, at scan and at clean

    static func testMacTweaksGate() {
        print("Testing MacTweaks gate...")
        let fx = MacTweaksFixture("gate")
        let env = fx.environment
        let fm = FileManager.default
        let apps = fx.root + "/Applications"
        let caches = fx.home + "/Library/Caches"
        func allowed(_ path: String, _ id: MacTweaksStorage.RowID) -> Bool {
            MacTweaksStorage.isAllowed(path, id, environment: env)
        }

        let installer = fx.makeApp(apps + "/Install macOS Sequoia.app", bundleID: "com.apple.InstallAssistant.macOSSequoia")
        let fakeInstaller = fx.makeApp(apps + "/Install macOS Free Upgrade.app", bundleID: "com.example.upgrader")
        let pages = fx.makeApp(apps + "/Pages.app", bundleID: "com.apple.iWork.Pages")
        let notKeynote = fx.makeApp(apps + "/Keynote.app", bundleID: "com.example.keynote-clone")
        let cache = fx.make(caches + "/com.example.app/blob", bytes: 2_000)
        assertTrue(allowed(installer, .installers), "An Apple installer passes")
        assertTrue(!allowed(fakeInstaller, .installers), "An installer without the InstallAssistant id is refused")
        assertTrue(allowed(pages, .pages), "Apple's Pages passes")
        assertTrue(!allowed(notKeynote, .keynote), "A non-Apple app with an Apple app's name is refused")
        assertTrue(!allowed(pages, .keynote), "...and an app only passes for its own row")
        // An app borrowing an Apple identity through a symlinked Contents or Info.plist.
        let realNumbers = fx.makeApp(fx.base + "/elsewhere/Numbers.app", bundleID: "com.apple.iWork.Numbers")
        try? fm.createDirectory(atPath: apps + "/Numbers.app", withIntermediateDirectories: true)
        try? fm.createSymbolicLink(atPath: apps + "/Numbers.app/Contents", withDestinationPath: realNumbers + "/Contents")
        assertEqual(MacTweaksStorage.bundleIdentifier(ofApp: apps + "/Numbers.app"), nil, "A symlinked Contents is not read")
        assertTrue(!allowed(apps + "/Numbers.app", .numbers), "...so the app is refused")
        let realIMovie = fx.makeApp(fx.base + "/elsewhere/iMovie.app", bundleID: "com.apple.iMovieApp")
        try? fm.createDirectory(atPath: apps + "/iMovie.app/Contents", withIntermediateDirectories: true)
        try? fm.createSymbolicLink(atPath: apps + "/iMovie.app/Contents/Info.plist", withDestinationPath: realIMovie + "/Contents/Info.plist")
        assertTrue(!allowed(apps + "/iMovie.app", .imovie), "...and so is one with a symlinked Info.plist")
        assertTrue(allowed(caches + "/com.example.app", .caches), "Another app's cache passes")
        assertTrue(!allowed(cache, .caches), "Only the cache folder's own entries, not what is inside them")

        // The lexical half: absolute, plain, inside the row's folders, never the folder itself.
        assertTrue(!allowed(caches + "/../Caches/com.example.app", .caches), "A .. segment is refused")
        assertTrue(!allowed(caches + "/./com.example.app", .caches), "A . segment is refused")
        assertTrue(!allowed(caches + "//com.example.app", .caches), "An empty segment is refused")
        assertTrue(!allowed(caches + "/com.example.app/", .caches), "A trailing slash is refused")
        assertTrue(!allowed("Library/Caches/com.example.app", .caches), "A relative path is refused")
        assertTrue(!allowed(caches, .caches), "The root itself is refused")
        assertTrue(!allowed(apps, .installers), "...for every row")
        fx.make(fx.home + "/Library/Preferences/com.example.plist", bytes: 10)
        assertTrue(!allowed(fx.home + "/Library/Preferences/com.example.plist", .caches), "A path outside the row's roots is refused")
        assertTrue(!allowed(caches + "/com.example.app", .installers), "...as is one from another row's root")
        assertTrue(!allowed("/etc/hosts", .caches), "...and anything outside the fake Mac")

        // The physical half: the last component is never a symlink, and no symlinked folder
        // on the way leads out of the root.
        try? fm.createDirectory(atPath: fx.home + "/Documents/Taxes", withIntermediateDirectories: true)
        try? fm.createSymbolicLink(atPath: caches + "/linked", withDestinationPath: fx.home + "/Documents/Taxes")
        assertTrue(!allowed(caches + "/linked", .caches), "A symlinked last component is refused")
        try? fm.createDirectory(atPath: fx.base + "/elsewhere/iPhone Software Updates", withIntermediateDirectories: true)
        let away = fx.make(fx.base + "/elsewhere/iPhone Software Updates/iPhone.ipsw", bytes: 1_000)
        try? fm.createDirectory(atPath: fx.home + "/Library", withIntermediateDirectories: true)
        try? fm.createSymbolicLink(atPath: fx.home + "/Library/iTunes", withDestinationPath: fx.base + "/elsewhere")
        let throughLink = fx.home + "/Library/iTunes/iPhone Software Updates/iPhone.ipsw"
        assertTrue(fm.fileExists(atPath: throughLink) && fm.fileExists(atPath: away), "(the link leads out of the home folder)")
        assertTrue(!allowed(throughLink, .iosUpdates), "A symlinked parent leading out of the root is refused")
        try? fm.removeItem(atPath: fx.home + "/Library/iTunes")
        let realUpdate = fx.make(fx.home + "/Library/iTunes/iPhone Software Updates/iPhone.ipsw", bytes: 1_000)
        assertTrue(allowed(realUpdate, .iosUpdates), "...where the same path without the link passes")
        try? fm.createSymbolicLink(atPath: caches + "/outside", withDestinationPath: fx.base + "/elsewhere")
        assertTrue(!allowed(caches + "/outside/iPhone Software Updates", .caches), "A path through a symlinked entry is refused")

        // macOS's own caches and Lightspot's stay, by name and by prefix, in any case.
        for name in ["com.apple.Safari", "COM.APPLE.akd", "CloudKit", "GeoServices", "SiriTTS", "AAProfilePicture_0F2C.png",
                     "Brushes", "MiniLauncher", "mbuseragent", "com.lightspot.app", ".DS_Store"] {
            fx.make(caches + "/" + name + "/x", bytes: 10)
            assertTrue(!allowed(caches + "/" + name, .caches), "\(name) is macOS's or Lightspot's and stays")
        }
        assertTrue(MacTweaksStorage.isAppleCache("familycircled") && !MacTweaksStorage.isAppleCache("Google")
                   && !MacTweaksStorage.isAppleCache("com.google.Chrome") && !MacTweaksStorage.isAppleCache("GIPPseudonymousID"),
                   "Third-party names are not taken for macOS's")

        // GarageBand's library only while nothing else uses it; simulators by device folder.
        let library = fx.root + "/Library/Application Support/GarageBand"
        fx.make(library + "/Instruments/piano", bytes: 10)
        fx.make(fx.root + "/Library/Application Support/Other/x", bytes: 10)
        assertTrue(allowed(library, .garageband), "GarageBand's library passes")
        assertTrue(!allowed(fx.root + "/Library/Application Support/Other", .garageband), "...but no other folder beside it")
        fx.setInstalledApps(["com.apple.logic10"])
        assertTrue(!allowed(library, .garageband), "...and not while Logic Pro is installed")
        fx.setInstalledApps([])
        let devices = fx.home + "/Library/Developer/CoreSimulator/Devices"
        fx.make(devices + "/0E9C4D3A-6E2B-4C8F-9C1D-2F3A4B5C6D7E/data/x", bytes: 10)
        assertTrue(allowed(devices + "/0E9C4D3A-6E2B-4C8F-9C1D-2F3A4B5C6D7E", .simulators), "A simulator device folder passes")
        fx.make(devices + "/device_set.plist/x", bytes: 10)
        assertTrue(!allowed(devices + "/device_set.plist", .simulators), "...but nothing that isn't one")
        let aerials = fx.root + "/Library/Application Support/com.apple.idleassetsd/Customer"
        fx.make(aerials + "/4KSDR240FPS/a.mov", bytes: 10)
        fx.make(aerials + "/TVIdleScreenStrings.bundle/x", bytes: 10)
        assertTrue(allowed(aerials + "/4KSDR240FPS", .aerials), "An aerial video folder passes")
        assertTrue(!allowed(aerials + "/TVIdleScreenStrings.bundle", .aerials), "...not the strings bundle macOS installs")
        assertTrue(!allowed(fx.home + "/Documents/Taxes", .caches), "A user document is never a target")
        // Even a system root misplaced inside the user's Documents offers nothing there.
        var misplaced = env
        misplaced.systemRoot = fx.home + "/Documents/root"
        let inDocuments = fx.makeApp(fx.home + "/Documents/root/Applications/Install macOS Sequoia.app",
                                     bundleID: "com.apple.InstallAssistant.macOSSequoia")
        assertTrue(!MacTweaksStorage.isAllowed(inDocuments, .installers, environment: misplaced),
                   "Nothing in a folder macOS guards passes, whatever the roots say")
        assertTrue(!allowed(caches + "/missing", .caches), "Nothing that isn't there")

        print("✅ MacTweaks gate passed all tests!\n")
    }

    // MARK: Test 42: every Free Up Space row, as the spec's table has it

    /// A fake Mac with something for every row.
    static func stockMacTweaksFixture(_ name: String) -> (fixture: MacTweaksFixture, unavailable: String, available: String) {
        let fx = MacTweaksFixture(name)
        let apps = fx.root + "/Applications"
        fx.makeApp(apps + "/Install macOS Sequoia.app", bundleID: "com.apple.InstallAssistant.macOSSequoia", bytes: 300_000)
        fx.makeApp(apps + "/Install macOS Free Upgrade.app", bundleID: "com.example.upgrader")
        fx.makeApp(apps + "/GarageBand.app", bundleID: "com.apple.garageband10", bytes: 200_000)
        fx.makeApp(apps + "/iMovie.app", bundleID: "com.apple.iMovieApp", bytes: 150_000)
        fx.makeApp(apps + "/Numbers.app", bundleID: "com.example.numbers", bytes: 80_000)
        fx.makeApp(apps + "/Pages.app", bundleID: "com.apple.iWork.Pages", bytes: 90_000)
        fx.make(fx.root + "/Library/Application Support/GarageBand/Instruments/piano", bytes: 120_000)
        fx.make(fx.root + "/Library/Application Support/Logic/Sampler/strings", bytes: 60_000)
        fx.make(fx.root + "/Library/Audio/Apple Loops/Apple/Loops/beat", bytes: 40_000)
        fx.make(fx.home + "/Library/iTunes/iPhone Software Updates/iPhone_17.ipsw", bytes: 250_000)
        fx.make(fx.home + "/Library/iTunes/iPad Software Updates/iPad_17.ipsw", bytes: 220_000)
        fx.make(fx.home + "/Library/iTunes/iPad Software Updates/.DS_Store", bytes: 6_000)
        let devices = fx.home + "/Library/Developer/CoreSimulator/Devices"
        let unavailable = devices + "/0E9C4D3A-6E2B-4C8F-9C1D-2F3A4B5C6D7E"
        let available = devices + "/7A1B2C3D-4E5F-4061-8273-9A0B1C2D3E4F"
        fx.make(unavailable + "/data/Library/blob", bytes: 70_000)
        fx.make(available + "/data/Library/blob", bytes: 70_000)
        fx.write("developer-dir", fx.developer + "\n")
        fx.write("simctl-list.json", """
            {"devices": {
              "com.apple.CoreSimulator.SimRuntime.iOS-16-0": [
                {"dataPath": "\(unavailable)/data", "udid": "0E9C4D3A-6E2B-4C8F-9C1D-2F3A4B5C6D7E", "isAvailable": false, "name": "iPhone 14"},
                {"dataPath": "\(fx.base)/elsewhere/AB12CD34-0000-4000-8000-000000000000/data", "isAvailable": false, "name": "Stray"}
              ]
            }}
            """)
        fx.write("simctl-devices.txt", unavailable + "\n")
        fx.write("snapshots.txt", "2026-10-30-101112\n2026-10-30-111213\n")
        let aerials = fx.root + "/Library/Application Support/com.apple.idleassetsd/Customer"
        fx.make(aerials + "/4KSDR240FPS/AB12.mov", bytes: 180_000)
        fx.make(aerials + "/TVIdleScreenStrings.bundle/Contents/strings", bytes: 4_000)
        fx.make(aerials + "/entries.json", bytes: 2_000)
        let wallpaper = fx.home + "/Library/Application Support/com.apple.wallpaper/Store/Index.plist"
        try? FileManager.default.createDirectory(atPath: (wallpaper as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let index = try? PropertyListSerialization.data(fromPropertyList: ["AllSpacesAndDisplays": ["Linked": ["Content": ["Choices": [["Provider": "com.apple.wallpaper.choice.aerials"]]]]]],
                                                         format: .binary, options: 0)
        FileManager.default.createFile(atPath: wallpaper, contents: index)
        let caches = fx.home + "/Library/Caches"
        fx.make(caches + "/com.example.app/Cache.db", bytes: 110_000)
        fx.make(caches + "/Google/Chrome/blob", bytes: 130_000)
        fx.make(caches + "/com.apple.Safari/blob", bytes: 50_000)
        fx.make(caches + "/CloudKit/blob", bytes: 50_000)
        fx.make(caches + "/com.lightspot.app/blob", bytes: 50_000)
        try? FileManager.default.createDirectory(atPath: caches + "/EmptyApp", withIntermediateDirectories: true)
        return (fx, unavailable, available)
    }

    static func testMacTweaksScan() {
        print("Testing MacTweaks scan...")
        let (fx, unavailable, _) = stockMacTweaksFixture("scan")
        let apps = fx.root + "/Applications"
        let pages = apps + "/Pages.app"
        fx.setForeign([pages])
        let rows = MacTweaksStorage.scan(fx.environment)
        func row(_ id: MacTweaksStorage.RowID) -> MacTweaksRow? { rows.first { $0.id == id.rawValue } }
        func targets(_ id: MacTweaksStorage.RowID) -> [String] { row(id)?.items.map(\.target) ?? [] }

        assertEqual(rows.map(\.id), ["installers", "ios-updates", "simulators", "snapshots", "aerials", "garageband", "imovie",
                                     "pages", "caches", "clean-dev-mac", "storage-settings"],
                    "Every row with something to offer, in the table's order, the links last; Numbers isn't Apple's, Keynote isn't there")
        assertEqual(Set(rows.filter(\.isDefault).map(\.id)), ["installers", "ios-updates", "simulators"],
                    "Installers, iPhone updates and simulators are ticked; the rest are not")
        assertEqual(targets(.installers), [apps + "/Install macOS Sequoia.app"], "Only Apple's installer")
        assertEqual(targets(.iosUpdates), [fx.home + "/Library/iTunes/iPhone Software Updates/iPhone_17.ipsw",
                                           fx.home + "/Library/iTunes/iPad Software Updates/iPad_17.ipsw"],
                    "Both update folders, nothing hidden")
        assertEqual(targets(.simulators), [unavailable], "The unavailable device simctl names, inside Devices only")
        assertEqual(row(.simulators)?.tags, ["Deleted right away"], "Simulators say they are deleted right away")
        assertEqual(row(.simulators)?.caveat, "Deleted right away by simctl, not moved to the Trash.", "...in the warning too")
        assertEqual(targets(.snapshots), ["2026-10-30-101112", "2026-10-30-111213"], "Snapshot dates: tmutil's lines that start with a digit")
        assertEqual(row(.snapshots)?.bytes, nil, "A snapshot's size is unknown")
        assertEqual(row(.snapshots)?.value, "2 snapshots", "...so the row shows the count")
        assertEqual(row(.snapshots)?.tags, ["Deleted right away", "May ask for password"], "Snapshots may ask for the password and are deleted right away")
        assertEqual(targets(.aerials), [fx.root + "/Library/Application Support/com.apple.idleassetsd/Customer/4KSDR240FPS"],
                    "The aerial video folders only")
        assertEqual(row(.aerials)?.caveat, "You use an aerial wallpaper or screen saver now, so macOS will download it again.",
                    "An aerial in the wallpaper index brings the warning")
        assertEqual(targets(.garageband), [apps + "/GarageBand.app", fx.root + "/Library/Application Support/GarageBand",
                                           fx.root + "/Library/Application Support/Logic", fx.root + "/Library/Audio/Apple Loops/Apple"],
                    "GarageBand comes with its sound library")
        assertEqual(row(.garageband)?.caveat, nil, "...and no warning while nothing else uses it")
        assertEqual(targets(.pages), [pages], "Pages is offered")
        assertEqual(row(.pages)?.tags, ["May ask for password"], "...with the password tag, since another user owns it")
        assertEqual(row(.imovie)?.tags, [], "...which an app this user owns doesn't get")
        assertEqual(targets(.caches), [fx.home + "/Library/Caches/Google", fx.home + "/Library/Caches/com.example.app"],
                    "Other apps' caches; macOS's, Lightspot's and empty ones stay out")
        assertEqual(row(.cleanDevMac)?.link, .cleanDevMac, "A link row opens Clean Dev Mac")
        assertEqual(row(.storageSettings)?.link, .settings(deepLink: "x-apple.systempreferences:com.apple.settings.Storage"),
                    "...and another opens Storage settings")
        assertEqual(SettingsProvider.shared.items.first { $0.name == "Storage" }?.deepLink, MacTweaksStorage.storageSettingsLink,
                    "...the link SettingsProvider opens")
        assertTrue(rows.filter(\.isLink).allSatisfy { $0.items.isEmpty && !$0.isDefault }, "Link rows hold nothing and are never ticked")
        for item in rows.filter({ !$0.isLink && $0.id != "snapshots" }).flatMap(\.items) {
            assertEqual(item.bytes, fx.kb(item.target), "\(item.target) is sized like du, in allocated bytes")
        }
        for id in ["installers", "ios-updates", "simulators", "aerials", "garageband", "imovie", "pages", "caches"] {
            let found = rows.first { $0.id == id }
            assertEqual(found?.bytes, found?.items.reduce(0) { $0 + $1.bytes }, "\(id)'s size is its items'")
        }
        assertTrue(fx.programsRun.allSatisfy { !$0.hasPrefix("/usr/bin/xcrun") }, "xcrun is never run")
        assertEqual(fx.programsRun, [fx.bin + "/xcode-select -p", fx.developer + "/usr/bin/simctl list devices unavailable -j",
                                     fx.bin + "/tmutil listlocalsnapshotdates /"],
                    "The scan runs xcode-select, simctl and tmutil once each, and nothing else")
        assertTrue(fx.adminScripts.isEmpty, "A scan never asks for the password")
        assertEqual(fx.launchServicesQueries, 2, "LaunchServices is asked about Logic Pro and MainStage once, for GarageBand's library")

        // Logic Pro or MainStage keep the sound library, and the row says which.
        fx.setInstalledApps(["com.apple.logic10"])
        let shared = MacTweaksStorage.scan(fx.environment, only: ["garageband"])
        assertEqual(shared.map(\.id), ["garageband"], "`only` limits the scan to those rows")
        assertEqual(shared.first?.items.map(\.target), [apps + "/GarageBand.app"], "With Logic Pro installed, only the app goes")
        assertEqual(shared.first?.caveat, "Its sound library stays, because Logic Pro uses it too.", "...and the row says why")
        fx.setInstalledApps(["com.apple.logic10", "com.apple.mainstage3"])
        assertEqual(MacTweaksStorage.scan(fx.environment, only: ["garageband"]).first?.caveat,
                    "Its sound library stays, because Logic Pro and MainStage use it too.", "Both are named")
        fx.setInstalledApps([])

        // Without an aerial in use, no warning; with nothing anywhere, only the links.
        FileManager.default.createFile(atPath: fx.home + "/Library/Application Support/com.apple.wallpaper/Store/Index.plist",
                                       contents: try? PropertyListSerialization.data(fromPropertyList: ["Provider": "default"], format: .binary, options: 0))
        assertEqual(MacTweaksStorage.scan(fx.environment, only: ["aerials"]).first?.caveat, nil, "No aerial in use, no warning")
        let empty = MacTweaksFixture("scan-empty")
        assertEqual(MacTweaksStorage.scan(empty.environment).map(\.id), ["clean-dev-mac", "storage-settings"],
                    "Rows with nothing to offer are hidden")
        assertEqual(empty.programsRun, [empty.bin + "/tmutil listlocalsnapshotdates /"],
                    "...and with no simulator folder, xcode-select is not even asked")
        assertEqual(empty.launchServicesQueries, 0, "...nor LaunchServices, without GarageBand")

        // App caches leaves whatever Clean Dev Mac's rules reach to the cleaner, whole entries.
        let caches = fx.home + "/Library/Caches"
        fx.make(caches + "/com.microsoft.VSCode.ShipIt/update.zip", bytes: 30_000)
        func cdmRule(_ patterns: [String]) -> CleanDevMacRule {
            CleanDevMacRule(kind: .paths, icon: "🧪", name: "Rule", desc: "", method: .rm, isDefault: true, patterns: patterns, procs: [])
        }
        let cdm = CleanDevMacRuleSet(rules: [cdmRule(["~/Library/Caches/Google", "~/Library/Caches/*.ShipIt"]),
                                             cdmRule(["~/Library/Caches/com.example.app/Sub/*", "~/.npm/_cacache", "@cache/clang"])],
                                     terminalOnly: [], source: .bundled)
        assertEqual(MacTweaksStorage.cacheGlobs(of: cdm, home: fx.home), ["Google", "*.ShipIt", "com.example.app"],
                    "The cleaner's reach in ~/Library/Caches, one glob per entry")
        assertEqual(MacTweaksStorage.cacheGlobs(of: CleanDevMacRuleSet(rules: [cdmRule(["~/Library/Caches"])], terminalOnly: [], source: .bundled), home: fx.home),
                    ["*"], "A rule over the whole folder takes every entry")
        assertEqual(MacTweaksStorage.scan(fx.environment, only: ["caches"]).first?.items.map { ($0.target as NSString).lastPathComponent },
                    ["Google", "com.example.app", "com.microsoft.VSCode.ShipIt"], "(without the cleaner's rules, App caches offers these)")
        fx.setCleanDevMacRules(cdm)
        assertTrue(MacTweaksStorage.scan(fx.environment, only: ["caches"]).isEmpty, "With them, nothing the cleaner offers is counted here too")
        assertTrue(!MacTweaksStorage.isAllowed(caches + "/google", .caches, environment: fx.environment)
                   && !MacTweaksStorage.isAllowed(caches + "/com.microsoft.VSCode.ShipIt", .caches, environment: fx.environment),
                   "...nor allowed, whatever the case")
        fx.make(caches + "/com.other.app/blob", bytes: 20_000)
        assertEqual(MacTweaksStorage.scan(fx.environment, only: ["caches"]).first?.items.map(\.target), [caches + "/com.other.app"],
                    "Other apps' caches are still offered")
        assertTrue(row(.caches)?.detail.hasSuffix("Developer and browser caches are in Clean Dev Mac.") == true, "...and the row says where the rest are")
        fx.setCleanDevMacRules(nil)
        // Where the rules come from when the cleaner holds none: cdm's own folder, never GitHub.
        let localRules = fx.home + "/.cleandevmac/rules"
        try? FileManager.default.createDirectory(atPath: localRules, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: localRules + "/index.json", contents: Data(#"{"patternFiles": ["mine.json"]}"#.utf8))
        FileManager.default.createFile(atPath: localRules + "/mine.json", contents: Data(#"{"categories": [{"name": "Mine", "paths": ["~/Library/Caches/Mine"]}]}"#.utf8))
        assertEqual(CleanDevMacProvider.shared.heldRules, nil, "(the cleaner has not scanned here)")
        let found = MacTweaksStorage.cleanDevMacRules(home: fx.home)
        assertEqual(found?.source, .local, "Without rules in memory, cdm's local folder is read")
        assertEqual(MacTweaksStorage.cacheGlobs(of: found, home: fx.home), ["Mine"], "...and used")

        // The text a scan hands tmutil and simctl parsing.
        assertEqual(MacTweaksStorage.snapshotDates(tmutilOutput: "Snapshot dates for disk /:\n2026-10-30-101112\n  2026-10-30-111213 \nnot a date\n2026-10-30-12;rm\n"),
                    ["2026-10-30-101112", "2026-10-30-111213"], "Only dates go to tmutil")
        assertEqual(MacTweaksStorage.unavailableSimulatorFolders(json: #"{"devices":{"r":[{"udid":"U-1"},{"dataPath":"/d/U-2/data"},{"name":"x"}]}}"#, devices: "/d"),
                    ["/d/U-1", "/d/U-2"], "A device without a dataPath is found by its udid")
        assertEqual(MacTweaksStorage.unavailableSimulatorFolders(json: "not json", devices: "/d"), [], "Garbage from simctl offers nothing")

        print("✅ MacTweaks scan passed all tests!\n")
    }

    // MARK: Test 43: cleaning — the Trash, the administrator batch, simctl, tmutil, verify, receipt

    static func testMacTweaksClean() {
        print("Testing MacTweaks clean...")
        let fm = FileManager.default
        let (fx, unavailable, available) = stockMacTweaksFixture("clean")
        let apps = fx.root + "/Applications"
        let trash = fx.home + "/.Trash"
        let caches = fx.home + "/Library/Caches"
        let iPhoneUpdate = fx.make(fx.home + "/Library/iTunes/iPhone Software Updates/Update.ipsw", bytes: 100_000)
        let iPadUpdate = fx.make(fx.home + "/Library/iTunes/iPad Software Updates/Update.ipsw", bytes: 100_000)
        fx.make(trash + "/Update.ipsw", bytes: 10)
        let pages = apps + "/Pages.app"
        let stuckCache = caches + "/com.example.app"
        // Two updates another user owns that the Trash refuses: the administrator moves them,
        // to names free in the Trash and in the batch. Pages, also another user's, moves on
        // its own. A cache this user owns that won't move is protected by macOS.
        fx.setForeign([iPhoneUpdate, iPadUpdate, pages])
        fx.setStuck([iPhoneUpdate, iPadUpdate, stuckCache])
        let rows = MacTweaksStorage.scan(fx.environment)
        let ticked = rows.filter { ["installers", "ios-updates", "simulators", "snapshots", "pages", "caches"].contains($0.id) }
        assertEqual(ticked.count, 6, "(six rows ticked)")
        let before = ticked.reduce(Int64(0)) { $0 + ($1.bytes ?? 0) }
        let stuckBytes = fx.kb(stuckCache)
        fx.clearRecords()
        let logPath = fx.environment.logURL.path
        try? fm.createDirectory(atPath: (logPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        fm.createFile(atPath: logPath, contents: Data(repeating: 0x2E, count: 1_200_000))

        let steps = ResultBox<[String]>()
        steps.value = []
        let lock = NSLock()
        let (receipt, after) = MacTweaksStorage.apply(ticked, environment: fx.environment) { line in
            lock.lock(); steps.value?.append(line); lock.unlock()
        }

        assertEqual(fx.adminScripts.count, 1, "One administrator batch for the whole apply")
        let script = fx.adminScripts.first ?? ""
        assertTrue(script.hasPrefix("exec </dev/null; ( ") && script.hasSuffix("; exit 0"),
                   "The batch reads nothing from the pty, and always exits 0: a failed step is never taken for a failed prompt")
        func physicalFolder(_ path: String) -> String { MacTweaksStorage.resolved((path as NSString).deletingLastPathComponent) ?? "" }
        let firstMove = MacTweaksStorage.guardedMove(iPhoneUpdate, to: trash + "/Update 2.ipsw", trash: trash, physicalParent: physicalFolder(iPhoneUpdate))
        let secondMove = MacTweaksStorage.guardedMove(iPadUpdate, to: trash + "/Update 3.ipsw", trash: trash, physicalParent: physicalFolder(iPadUpdate))
        assertTrue(script.contains("( \(firstMove) ) 2>&1; printf '\\n%s %d %d\\n' '__LS_"),
                   "The first update moves to a name the Trash doesn't hold, its status printed on a line of its own")
        assertTrue(firstMove.hasPrefix("if cd -P -- '\((iPhoneUpdate as NSString).deletingLastPathComponent)' 2>/dev/null && [ \"$(pwd -P)\" = '\(physicalFolder(iPhoneUpdate))' ]"),
                   "...from inside the update's folder, and only while that is where the gate found it")
        assertTrue(firstMove.contains("[ ! -e '\(trash)/Update 2.ipsw' ] && [ ! -L '\(trash)/Update 2.ipsw' ]")
                   && firstMove.contains("[ ! -L './Update.ipsw' ]") && firstMove.contains("then /bin/mv -n './Update.ipsw' '\(trash)/Update 2.ipsw'"),
                   "...moving ./Update.ipsw with mv -n, guarded as it runs: nothing at that name yet, nothing a symlink")
        assertTrue(script.contains("( \(secondMove) ) 2>&1; printf"), "...and the second to one the batch hasn't used either")
        assertTrue(script.contains("( '\(fx.bin)/tmutil' deletelocalsnapshots '2026-10-30-101112' ) 2>&1; printf")
                   && script.contains("( '\(fx.bin)/tmutil' deletelocalsnapshots '2026-10-30-111213' ) 2>&1; printf"),
                   "Each snapshot is deleted by tmutil in the batch")
        assertTrue(!script.contains("~") && !script.contains("$HOME"), "Every path in it is absolute, the Trash's too")
        assertTrue(!script.contains("Pages.app") && !script.contains("com.example.app"), "Nothing the Trash took, or macOS protects, is in it")
        assertEqual(steps.value, ["Moving 8 items to the Trash…", "macOS may ask for Touch ID or your password.", "Deleting unavailable simulators…",
                                  "Checking what was freed…"],
                    "One progress line per step, simctl after the batch: nothing slow between the checks and the prompt")

        assertTrue(fm.fileExists(atPath: trash + "/Update 2.ipsw") && fm.fileExists(atPath: trash + "/Update 3.ipsw")
                   && fm.fileExists(atPath: trash + "/Update.ipsw"), "The administrator moved both updates into the Trash, overwriting nothing")
        assertTrue(fm.fileExists(atPath: trash + "/Pages.app") && fm.fileExists(atPath: trash + "/Install macOS Sequoia.app")
                   && fm.fileExists(atPath: trash + "/Google"), "The Trash took the rest")
        assertTrue(fm.fileExists(atPath: stuckCache), "The protected cache stays")
        assertTrue(!fm.fileExists(atPath: unavailable) && fm.fileExists(atPath: available), "simctl deleted the unavailable simulator only")
        assertTrue(fx.programsRun.contains(fx.developer + "/usr/bin/simctl delete unavailable"), "...as this user, outside the batch")
        assertEqual(fx.read("deleted-snapshots.txt"), "2026-10-30-101112\n2026-10-30-111213\n", "tmutil deleted both snapshots")
        assertTrue(fm.fileExists(atPath: fx.root + "/Library/Application Support/GarageBand"), "Nothing unticked was touched")

        // Verified by scanning again: freed is before minus after, and what stayed is said.
        assertEqual(after.map(\.id), ["caches"], "Rescanned, only the protected cache is left")
        assertEqual(receipt.headline, "Freed \(MacTweaksProvider.size(before - stuckBytes)).", "Freed is before minus after")
        assertTrue(receipt.lines.contains("Deleted 1 unavailable simulator.") && receipt.lines.contains("Deleted 2 local snapshots."),
                   "The receipt counts what was deleted")
        assertTrue(receipt.lines.first?.hasPrefix("Moved 7 items to the Trash (") == true, "...and what went to the Trash: \(receipt.lines)")
        assertTrue(receipt.lines.contains { $0.hasPrefix("1 item (\(MacTweaksProvider.size(stuckBytes))) is protected by macOS and stays") },
                   "...and what macOS protects, with its size")
        assertEqual(receipt.problems, [], "Nothing else stayed")
        assertEqual(receipt.notes, ["Empty the Trash to get the space back."], "Something went to the Trash, so empty it")

        let log = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
        assertTrue(log.hasPrefix(String(repeating: "=", count: 50) + "\nTruncated "), "The receipts log is capped like cdm's clean.log")
        assertTrue(log.utf8.count < 256 * 1024 + 8_000, "...keeping the newest 256 KiB")
        for expected in ["Mac Tweaks run (Lightspot): ", "▸ Free Up Space\n", "  trashed: /", "  protected by macOS: ~/Library/Caches/com.example.app",
                         "  moved by the administrator: ~/Library/iTunes/iPhone Software Updates/Update.ipsw",
                         "  simctl delete unavailable: done", "  administrator batch (4 steps): ran (status 0)", "  freed: ", "Finished: "] {
            assertTrue(log.contains(expected), "The receipt is logged: '\(expected)'")
        }

        // A cancelled prompt: nothing that needs it changes, and the receipt says so.
        let (cancel, _, _) = stockMacTweaksFixture("cancel")
        let foreignUpdate = cancel.home + "/Library/iTunes/iPhone Software Updates/iPhone_17.ipsw"
        cancel.setForeign([foreignUpdate])
        cancel.setStuck([foreignUpdate])
        cancel.setAdminAnswer(.cancelled)
        let cancelRows = MacTweaksStorage.scan(cancel.environment).filter { $0.id == "ios-updates" || $0.id == "snapshots" }
        let cancelled = MacTweaksStorage.apply(cancelRows, environment: cancel.environment)
        assertEqual(cancel.adminScripts.count, 1, "The prompt is asked once")
        assertTrue(fm.fileExists(atPath: foreignUpdate) && cancel.read("deleted-snapshots.txt").isEmpty, "...and when it is cancelled nothing it covers changes")
        assertTrue(cancelled.receipt.problems.contains("~/Library/iTunes/iPhone Software Updates/iPhone_17.ipsw stays: it needs Touch ID or your password, and the prompt was cancelled."),
                   "The receipt names what stayed and why: \(cancelled.receipt.problems)")
        assertTrue(cancelled.receipt.problems.contains("2 snapshots stay: they need Touch ID or your password, and the prompt was cancelled."),
                   "...snapshots too")
        assertTrue(cancelled.receipt.lines.contains { $0.hasPrefix("Moved 1 item to the Trash") }, "What needed no password still went")
        cancel.setAdminAnswer(.refused("The administrator user name or password was incorrect."))
        let refusedRows = MacTweaksStorage.scan(cancel.environment).filter { $0.id == "ios-updates" }
        let refused = MacTweaksStorage.apply(refusedRows, environment: cancel.environment)
        assertEqual(refused.receipt.problems, ["~/Library/iTunes/iPhone Software Updates/iPhone_17.ipsw stays: it needs Touch ID or your password, and macOS didn't accept it."],
                    "A refused password is said too")

        // A step that fails in the batch: the receipt carries the tool's own reason.
        let (failing, _, _) = stockMacTweaksFixture("failing")
        let lockedFolder = failing.home + "/Library/iTunes/iPad Software Updates"
        let lockedUpdate = lockedFolder + "/iPad_17.ipsw"
        failing.setForeign([lockedUpdate])
        failing.setStuck([lockedUpdate])
        let failingRows = MacTweaksStorage.scan(failing.environment).filter { $0.id == "ios-updates" }
        try? fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lockedFolder)
        let failed = MacTweaksStorage.apply(failingRows, environment: failing.environment)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedFolder)
        assertEqual(failed.receipt.problems, ["~/Library/iTunes/iPad Software Updates/iPad_17.ipsw stays: the administrator couldn't move it (Permission denied)."],
                    "mv's own reason reaches the receipt")
        assertTrue(failed.receipt.lines.contains { $0.hasPrefix("Moved 1 item to the Trash") } && failing.adminScripts.count == 1,
                   "...the rest still went, with one prompt")

        // tmutil that can't answer afterwards: no snapshot is counted as deleted.
        let (silent, _, _) = stockMacTweaksFixture("silent")
        let silentRows = MacTweaksStorage.scan(silent.environment, only: ["snapshots"])
        silent.write("tmutil-fails", "")
        let unanswered = MacTweaksStorage.apply(silentRows, environment: silent.environment)
        assertEqual(unanswered.receipt.problems, ["Time Machine didn't say which snapshots are left, so none are counted as deleted."],
                    "Snapshots whose deletion can't be checked are not claimed")
        assertTrue(unanswered.receipt.lines.isEmpty && unanswered.rescanned.first?.items.count == 2, "...and stay offered as they were")

        // The gate again at clean time, and things gone meanwhile.
        let (late, _, _) = stockMacTweaksFixture("late")
        let lateRows = MacTweaksStorage.scan(late.environment).filter { $0.id == "caches" || $0.id == "installers" }
        let lateCaches = late.home + "/Library/Caches"
        try? fm.createDirectory(atPath: late.home + "/Documents/Taxes", withIntermediateDirectories: true)
        try? fm.removeItem(atPath: lateCaches + "/Google")
        try? fm.createSymbolicLink(atPath: lateCaches + "/Google", withDestinationPath: late.home + "/Documents/Taxes")
        try? fm.removeItem(atPath: late.root + "/Applications/Install macOS Sequoia.app")
        let lateResult = MacTweaksStorage.apply(lateRows, environment: late.environment)
        assertTrue(fm.fileExists(atPath: late.home + "/Documents/Taxes") && fm.fileExists(atPath: lateCaches + "/Google"),
                   "A path swapped for a symlink after the scan is refused at clean time")
        assertTrue(lateResult.receipt.problems.contains("~/Library/Caches/Google stays: it no longer passes Mac Tweaks' checks."),
                   "...and the receipt says so")
        assertTrue(!lateResult.receipt.problems.contains { $0.contains("Install macOS") }, "Something already gone is simply skipped")
        assertTrue(late.adminScripts.isEmpty, "With nothing for the administrator, no prompt at all")

        // A Trash name is reserved only after the Trash has taken everything else: a later
        // move of a same-named item can't take the administrator's name first.
        let (collide, _, _) = stockMacTweaksFixture("collide")
        let collideTrash = collide.home + "/.Trash"
        let rootsUpdate = collide.make(collide.home + "/Library/iTunes/iPhone Software Updates/Update.ipsw", bytes: 100_000)
        let ownUpdate = collide.make(collide.home + "/Library/iTunes/iPad Software Updates/Update.ipsw", bytes: 90_000)
        collide.setForeign([rootsUpdate])
        collide.setStuck([rootsUpdate])
        let collideRows = MacTweaksStorage.scan(collide.environment).filter { $0.id == "ios-updates" }
        let collided = MacTweaksStorage.apply(collideRows, environment: collide.environment)
        assertTrue(collide.adminScripts.first?.contains("'\(collideTrash)/Update 2.ipsw'") == true,
                   "The administrator's name is reserved after this user's Update.ipsw took the first")
        let sizeOf = { (path: String) in (try? fm.attributesOfItem(atPath: path)[.size] as? Int) ?? -1 }
        assertEqual([sizeOf(collideTrash + "/Update.ipsw"), sizeOf(collideTrash + "/Update 2.ipsw")], [90_000, 100_000],
                    "...so both are in the Trash, each under its own name, nothing moved into anything")
        assertTrue(!fm.fileExists(atPath: rootsUpdate) && !fm.fileExists(atPath: ownUpdate)
                   && collided.receipt.lines.first?.hasPrefix("Moved 4 items to the Trash") == true && collided.receipt.problems.isEmpty,
                   "...and the receipt counts them: \(collided.receipt.lines) \(collided.receipt.problems)")

        // The guard inside the script: a name taken between the reservation and the batch.
        let (race, _, _) = stockMacTweaksFixture("race")
        let racer = race.home + "/Library/iTunes/iPhone Software Updates/iPhone_17.ipsw"
        race.setForeign([racer])
        race.setStuck([racer])
        let raceRows = MacTweaksStorage.scan(race.environment).filter { $0.id == "ios-updates" }
        let raceTrash = race.home + "/.Trash"
        race.setBeforeAdmin { try? FileManager.default.createDirectory(atPath: raceTrash + "/iPhone_17.ipsw", withIntermediateDirectories: true) }
        let raced = MacTweaksStorage.apply(raceRows, environment: race.environment)
        assertTrue(fm.fileExists(atPath: racer) && (try? fm.contentsOfDirectory(atPath: raceTrash + "/iPhone_17.ipsw"))?.isEmpty == true,
                   "A folder appearing at the reserved name stops the move: the item stays, nothing goes inside the folder")
        assertTrue(raced.receipt.problems.contains("~/Library/iTunes/iPhone Software Updates/iPhone_17.ipsw stays: the administrator couldn't move it (the item or the Trash changed before the move)."),
                   "...and the receipt says why: \(raced.receipt.problems)")
        // A move counts only when the item is gone and its Trash name is there; an item gone
        // on its own is listed, and isn't counted as freed.
        let (vanish, _, _) = stockMacTweaksFixture("vanish")
        let ghost = vanish.home + "/Library/iTunes/iPhone Software Updates/iPhone_17.ipsw"
        vanish.setForeign([ghost])
        vanish.setStuck([ghost])
        let vanishRows = MacTweaksStorage.scan(vanish.environment).filter { $0.id == "ios-updates" }
        let keptBytes = vanishRows.first?.items.first { $0.target != ghost }?.bytes ?? 0
        vanish.setBeforeAdmin { try? FileManager.default.removeItem(atPath: ghost) }
        let vanished = MacTweaksStorage.apply(vanishRows, environment: vanish.environment)
        assertTrue(vanished.receipt.lines.first?.hasPrefix("Moved 1 item to the Trash") == true,
                   "An item that vanished before the administrator moved it is not counted as moved: \(vanished.receipt.lines)")
        assertEqual(vanished.receipt.problems, ["~/Library/iTunes/iPhone Software Updates/iPhone_17.ipsw: It was gone before Lightspot moved it."],
                    "...it is listed")
        assertEqual(vanished.receipt.headline, "Freed \(MacTweaksProvider.size(keptBytes)).", "...and freed counts only what Lightspot moved")
        // Taken during the prompt into the Trash under the very name Lightspot reserved (Finder,
        // say): the administrator didn't move it, whether the batch then ran (its guard
        // refuses) or the prompt was cancelled, so it is listed and not counted.
        let answers: [(String, QuickActionsProvider.PrivilegedRun)] = [("ran", .ran(status: 0, output: "")), ("cancelled", .cancelled)]
        for (label, answer) in answers {
            let (finder, _, _) = stockMacTweaksFixture("finder-\(label)")
            let taken = finder.home + "/Library/iTunes/iPhone Software Updates/iPhone_17.ipsw"
            finder.setForeign([taken])
            finder.setStuck([taken])
            finder.setAdminAnswer(answer)
            let finderRows = MacTweaksStorage.scan(finder.environment).filter { $0.id == "ios-updates" }
            let otherBytes = finderRows.first?.items.first { $0.target != taken }?.bytes ?? 0
            let reserved = finder.home + "/.Trash/iPhone_17.ipsw"
            finder.setBeforeAdmin { try? FileManager.default.moveItem(atPath: taken, toPath: reserved) }
            let found = MacTweaksStorage.apply(finderRows, environment: finder.environment)
            assertTrue(finder.adminScripts.first?.contains("'\(reserved)'") == true && fm.fileExists(atPath: reserved),
                       "Someone else put the item at the name the administrator was to use (\(label))")
            assertEqual(found.receipt.problems, ["~/Library/iTunes/iPhone Software Updates/iPhone_17.ipsw: It was gone before Lightspot moved it."],
                        "...so it is listed (\(label))")
            assertTrue(found.receipt.lines.first?.hasPrefix("Moved 1 item to the Trash") == true
                       && found.receipt.headline == "Freed \(MacTweaksProvider.size(otherBytes)).",
                       "...and not counted as moved or freed (\(label)): \(found.receipt.headline) \(found.receipt.lines)")
        }

        // The item's folder swapped, during the prompt, for a symlink to a folder holding a
        // same-named entry: root moves neither.
        let (swap, _, _) = stockMacTweaksFixture("swap")
        let updates = swap.home + "/Library/iTunes/iPhone Software Updates"
        let swapped = updates + "/iPhone_17.ipsw"
        swap.setForeign([swapped])
        swap.setStuck([swapped])
        let swapRows = MacTweaksStorage.scan(swap.environment).filter { $0.id == "ios-updates" }
        let decoy = swap.base + "/decoy"
        swap.make(decoy + "/iPhone_17.ipsw", bytes: 5_000)
        swap.setBeforeAdmin {
            try? FileManager.default.moveItem(atPath: updates, toPath: updates + ".real")
            try? FileManager.default.createSymbolicLink(atPath: updates, withDestinationPath: decoy)
        }
        let swapResult = MacTweaksStorage.apply(swapRows, environment: swap.environment)
        assertTrue(fm.fileExists(atPath: decoy + "/iPhone_17.ipsw") && fm.fileExists(atPath: updates + ".real/iPhone_17.ipsw")
                   && !fm.fileExists(atPath: swap.home + "/.Trash/iPhone_17.ipsw"),
                   "A swapped folder stops the administrator's move: the decoy and the real item both stay")
        assertTrue(swapResult.receipt.problems.contains("~/Library/iTunes/iPhone Software Updates/iPhone_17.ipsw stays: the administrator couldn't move it (the item or the Trash changed before the move)."),
                   "...and the receipt says why: \(swapResult.receipt.problems)")

        // "Operation not permitted" is mv's reason, not a phrase anywhere in what it printed,
        // which names both paths.
        let (phrase, _, _) = stockMacTweaksFixture("phrase")
        let lockedUpdates = phrase.home + "/Library/iTunes/iPad Software Updates"
        let worded = phrase.make(lockedUpdates + "/Operation not permitted.ipsw", bytes: 50_000)
        phrase.setForeign([worded])
        phrase.setStuck([worded])
        let phraseRows = MacTweaksStorage.scan(phrase.environment).filter { $0.id == "ios-updates" }
        try? fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lockedUpdates)
        let phrased = MacTweaksStorage.apply(phraseRows, environment: phrase.environment)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedUpdates)
        assertTrue(phrased.receipt.problems.contains("~/Library/iTunes/iPad Software Updates/Operation not permitted.ipsw stays: the administrator couldn't move it (Permission denied).")
                   && !phrased.receipt.lines.contains { $0.contains("protected") },
                   "A name holding the phrase isn't taken for macOS protecting it: \(phrased.receipt.problems) \(phrased.receipt.lines)")

        // "Protected" by the error, not the owner, and apps by App Management.
        let (refuse, _, _) = stockMacTweaksFixture("refuse")
        let refuseApps = refuse.root + "/Applications"
        let full = refuse.home + "/Library/Caches/com.example.app"
        let ownApp = refuseApps + "/Pages.app"
        let othersApp = refuseApps + "/iMovie.app"
        let othersVideos = refuse.root + "/Library/Application Support/com.apple.idleassetsd/Customer/4KSDR240FPS"
        refuse.setBroken([full])
        refuse.setForeign([othersApp, othersVideos])
        for locked in [ownApp, othersApp, othersVideos] { try? fm.setAttributes([.immutable: true], ofItemAtPath: locked) }
        let refuseRows = MacTweaksStorage.scan(refuse.environment).filter { ["pages", "imovie", "aerials", "caches"].contains($0.id) }
        let videoBytes = refuseRows.first { $0.id == "aerials" }?.bytes ?? 0
        let refusals = MacTweaksStorage.apply(refuseRows, environment: refuse.environment)
        for locked in [ownApp, othersApp, othersVideos] { try? fm.setAttributes([.immutable: false], ofItemAtPath: locked) }
        assertTrue(refusals.receipt.problems.contains { $0.hasPrefix("~/Library/Caches/com.example.app stays: ") && !$0.contains("protected") },
                   "A move that fails for another reason says macOS's own words, not \"protected\": \(refusals.receipt.problems)")
        assertTrue(refusals.receipt.problems.contains(MacTweaksStorage.appManagementAdvice(ownApp))
                   && refusals.receipt.problems.contains(MacTweaksStorage.appManagementAdvice(othersApp)),
                   "An app macOS won't let go, this user's or another's, points to App Management and to Finder")
        assertEqual(MacTweaksStorage.appManagementAdvice(ownApp),
                    "macOS didn't let Lightspot move Pages. Drag it to the Trash in Finder (⌥↵ shows it), or allow Lightspot under Privacy & Security › App Management.",
                    "...in those words")
        assertEqual(refusals.receipt.reveal, ownApp, "...and ⌥↵ on the receipt shows the first such app")
        assertTrue(refusals.receipt.lines.contains { $0.hasPrefix("1 item (\(MacTweaksProvider.size(videoBytes))) is protected by macOS") },
                   "What macOS refuses even the administrator, and isn't an app, is protected: \(refusals.receipt.lines)")
        assertTrue(fm.fileExists(atPath: ownApp) && fm.fileExists(atPath: othersApp) && fm.fileExists(atPath: othersVideos) && fm.fileExists(atPath: full),
                   "...and none of them moved")
        assertTrue(MacTweaksStorage.isAppBundle(ownApp, .pages) && MacTweaksStorage.isAppBundle(refuseApps + "/GarageBand.app", .garageband)
                   && !MacTweaksStorage.isAppBundle(full, .caches) && !MacTweaksStorage.isAppBundle(refuse.root + "/Library/Application Support/Logic", .garageband),
                   "An app is known by its row, not by a name ending in .app: the cache com.example.app is not one")
        assertTrue(MacTweaksStorage.isPermissionError(CocoaError(.fileWriteNoPermission)) && MacTweaksStorage.isPermissionError(POSIXError(.EACCES))
                   && MacTweaksStorage.isPermissionError(NSError(domain: NSCocoaErrorDomain, code: 513, userInfo: [NSUnderlyingErrorKey: POSIXError(.EPERM)]))
                   && !MacTweaksStorage.isPermissionError(CocoaError(.fileWriteOutOfSpace)) && !MacTweaksStorage.isPermissionError(POSIXError(.ENOSPC)),
                   "Permission errors are EPERM and EACCES, however Foundation wraps them")

        // EACCES is a folder's permissions, which root overrides: the administrator moves the
        // item, this user's included (an app in an Applications folder this user can't write).
        let (denied, _, _) = stockMacTweaksFixture("denied")
        let ownInstaller = denied.root + "/Applications/Install macOS Sequoia.app"
        denied.setDenied([ownInstaller])
        let deniedRows = MacTweaksStorage.scan(denied.environment, only: ["installers"])
        let deniedResult = MacTweaksStorage.apply(deniedRows, environment: denied.environment)
        assertTrue(denied.adminScripts.first?.contains("/bin/mv -n './Install macOS Sequoia.app' ") == true && !fm.fileExists(atPath: ownInstaller)
                   && deniedResult.receipt.lines.first?.hasPrefix("Moved 1 item to the Trash") == true && deniedResult.receipt.problems.isEmpty,
                   "A move refused with EACCES goes to the administrator, whoever owns the item: \(deniedResult.receipt.problems)")
        assertTrue(MacTweaksStorage.isAccessDenied(POSIXError(.EACCES)) && !MacTweaksStorage.isAccessDenied(POSIXError(.EPERM))
                   && !MacTweaksStorage.isAccessDenied(CocoaError(.fileWriteNoPermission)), "...and only EACCES does")

        // Freed counts what really went: the gate turning between scan and clean (Logic Pro
        // installed meanwhile) keeps GarageBand's library, and freed leaves it out.
        let (logic, _, _) = stockMacTweaksFixture("logic")
        let band = MacTweaksStorage.scan(logic.environment, only: ["garageband"])
        assertEqual(band.first?.items.count, 4, "(the app and its library are offered)")
        let appBytes = band.first?.items.first?.bytes ?? 0
        logic.setInstalledApps(["com.apple.logic10"])
        let banded = MacTweaksStorage.apply(band, environment: logic.environment)
        assertEqual(banded.receipt.headline, "Freed \(MacTweaksProvider.size(appBytes)).", "Freed is the app alone, the library having stayed")
        assertEqual(banded.receipt.problems.count, 3, "...and the receipt says each library folder stayed")

        print("✅ MacTweaks clean passed all tests!\n")
    }

    // MARK: Test 44: the administrator batch, exact on both of runPrivilegedScript's backends

    /// Hostile file names: the platform report's two lists (privileged_quoting_check.swift and
    /// quote_crosscheck.swift), without their leading slash, plus a few more.
    static let hostileNames = [
        "a b", "c'd", "x \"quoted\" y", "dollar $HOME and $(id -u) and `id`", "back\\slash\\n", "semi; colon & amp | pipe",
        "tab\there", "new\nline", "x|sudo -u root w", "Password: here", "unicode é ü 日本 🙂", "trailing space ",
        "x; sudo y", "x && sudo rm -rf z", "x|sudo y", "x;sudo y", "x& sudo y", "a;b&c|d", "x;'sudo y", "x \"q\" y",
        "$HOME `id`", "back\\slash", "ends with ;", "; sudo ; sudo ;",
        "-n starts with a dash", "--", "-", "-rf -- x", "* glob ?", "~tilde", "__LS_00000000 1 0",
    ]

    static func testMacTweaksAdminBatch() {
        print("Testing MacTweaks administrator batch...")
        let fm = FileManager.default
        let base = NSTemporaryDirectory() + "lightspot-mactweaks-batch-\(getpid())"
        try? fm.removeItem(atPath: base)
        defer { try? fm.removeItem(atPath: base) }
        for folder in ["a", "b"] { try? fm.createDirectory(atPath: base + "/" + folder, withIntermediateDirectories: true) }
        let names = hostileNames
        for name in names { fm.createFile(atPath: base + "/a/" + name, contents: Data("x".utf8)) }
        assertEqual((try? fm.contentsOfDirectory(atPath: base + "/a"))?.count, names.count, "(every hostile name is a file)")

        for name in names {
            let echoed = CleanDevMacEngine.run("/bin/sh", ["-c", "printf %s " + MacTweaksStorage.shellQuote(name)], timeout: 10).output
            assertEqual(echoed, name, "The shell reads back exactly '\(name)'")
        }
        // Every name moved as the administrator moves it (`guardedMove`: `./<name>` from inside
        // its folder), from one folder to the other, which stands in for the Trash.
        func moves(_ from: String, _ to: String) -> [String] {
            let physical = MacTweaksStorage.resolved(base + "/" + from) ?? ""
            return names.map {
                MacTweaksStorage.guardedMove(base + "/" + from + "/" + $0, to: base + "/" + to + "/" + $0, trash: base + "/" + to, physicalParent: physical)
            }
        }
        let tag = "__LS_1A2B3C4D"
        let steps = names.count

        // Runs `command` with /bin/sh -c and a stdin that stays open as a pty's does. If a step
        // read it, its end is closed after 5 s, so the test fails instead of hanging.
        func runWithOpenStdin(_ command: String) -> (output: String, status: Int32, seconds: TimeInterval) {
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.arguments = ["-c", command]
            let stdout = Pipe()
            let stdin = Pipe()
            shell.standardOutput = stdout
            shell.standardError = stdout
            shell.standardInput = stdin
            let started = Date()
            try? shell.run()
            let writer = stdin.fileHandleForWriting
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { try? writer.close() }
            let output = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            shell.waitUntilExit()
            return (output, shell.terminationStatus, Date().timeIntervalSince(started))
        }

        // The batch reads nothing from stdin, whichever backend runs it.
        let catScript = MacTweaksStorage.adminScript(["/bin/cat"], tag: tag)
        let catRun = runWithOpenStdin(catScript)
        assertTrue(catRun.seconds < 4 && MacTweaksStorage.batchResults(catRun.output, tag: tag)[1]?.status == 0,
                   "cat ends at once: the batch's stdin is /dev/null, not the pty (\(String(format: "%.1f", catRun.seconds)) s)")

        // The Touch ID pty: sudo runs the marked command with /bin/sh -c. Here /bin/sh runs it
        // as this user, its output going through the same verdict, with the pty's \r\n.
        let marker = "__LS_ROOT_TEST"
        let script = MacTweaksStorage.adminScript(moves("a", "b") + ["/bin/cat"], tag: tag)
        assertTrue(script.contains("then /bin/mv -n './-n starts with a dash' ") && script.contains("then /bin/mv -n './--' "),
                   "(a name starting with a dash reaches mv as ./-…, never as an option)")
        let markedRun = runWithOpenStdin(QuickActionsProvider.markedCommand(script, marker: marker))
        assertTrue(markedRun.seconds < 4, "...and after the marker, the marked command's stdin is /dev/null too")
        let printed = markedRun.output
        let verdict = QuickActionsProvider.touchIDVerdict(transcript: printed.replacingOccurrences(of: "\n", with: "\r\n"), marker: marker,
                                                         status: markedRun.status)
        guard case .ran(let status, let output) = verdict else {
            assertTrue(false, "The marker reaches the pty first, so the batch counts as run: \(verdict)")
            return
        }
        assertEqual(status, 0, "The batch exits 0")
        let results = MacTweaksStorage.batchResults(output, tag: tag)
        assertEqual(results.count, steps + 1, "Every step reports its status, a name that looks like a status line included")
        assertTrue((1...steps).allSatisfy { results[$0]?.status == 0 } && results[steps + 1]?.status == 0,
                   "...each one 0, and cat ends at once: stdin is /dev/null, not the pty")
        assertTrue(names.allSatisfy { fm.fileExists(atPath: base + "/b/" + $0) && !fm.fileExists(atPath: base + "/a/" + $0) },
                   "...having moved every name, whatever it holds")

        // The password dialog: the same script through do shell script, escaped as
        // runPrivilegedScript escapes it (without administrator privileges: no prompt here).
        var error: NSDictionary?
        let back = MacTweaksStorage.adminScript(moves("b", "a"), tag: tag)
        let result = NSAppleScript(source: QuickActionsProvider.doShellScriptSource(back, administrator: false))?.executeAndReturnError(&error)
        assertTrue(error == nil, "The batch runs under do shell script: \(String(describing: error))")
        let dialogResults = MacTweaksStorage.batchResults((result?.stringValue ?? "").replacingOccurrences(of: "\r", with: "\n"), tag: tag)
        assertTrue(dialogResults.count == steps && dialogResults.values.allSatisfy { $0.status == 0 }, "...reporting every step")
        assertTrue(names.allSatisfy { fm.fileExists(atPath: base + "/a/" + $0) }, "...and moving every name back")
        assertEqual(QuickActionsProvider.doShellScriptSource("echo \"a\\b\""), #"do shell script "echo \"a\\b\"" with administrator privileges"#,
                    "The administrator form is the one the password dialog runs")

        // Every step runs; each says how it went; the batch still exits 0.
        fm.createFile(atPath: base + "/one", contents: Data())
        let mixed = CleanDevMacEngine.run("/bin/sh", ["-c", MacTweaksStorage.adminScript(["/usr/bin/false", "exit 3", "/bin/mv -n '\(base)/missing' '\(base)/x'",
                                                                                        "/bin/mv -n '\(base)/one' '\(base)/two'"], tag: tag)], timeout: 10)
        assertEqual(mixed.status, 0, "A failed step never fails the batch")
        let mixedResults = MacTweaksStorage.batchResults(mixed.output, tag: tag)
        assertEqual([1, 2, 3, 4].map { mixedResults[$0]?.status }, [1, 3, 1, 0], "...each step's own status is printed after it")
        assertEqual(MacTweaksStorage.reason(mixedResults[3]?.output ?? ""), "No such file or directory", "...with what it printed")
        assertTrue(fm.fileExists(atPath: base + "/two"), "...and the steps after a failure, even one that exits, still run")
        // A step that ends without a line break, or prints a stray \r, can't hide a status line.
        let ragged = CleanDevMacEngine.run("/bin/sh", ["-c", MacTweaksStorage.adminScript(["printf 'no line break'", "printf 'carriage\\r'", "/usr/bin/false"], tag: tag)],
                                           timeout: 10)
        let raggedResults = MacTweaksStorage.batchResults(ragged.output, tag: tag)
        assertEqual([1, 2, 3].map { raggedResults[$0]?.status }, [0, 0, 1], "Each status line stands on a line of its own")
        assertEqual(raggedResults[1]?.output, "no line break", "...after its step's output")
        assertEqual(MacTweaksStorage.batchResults("first\r\n\(tag) 1 0\r\n \(tag) 2 1 \r\n", tag: tag).mapValues(\.status), [1: 0, 2: 1],
                    "...whatever \r and spaces surround it")

        // The guard on each root mv, run here as this user: the item in its folder, the Trash
        // beside it. `change` is what happens during the prompt, after the gate's check;
        // `afterChecks`, shell commands run once the guard's checks have passed, just before mv.
        func guarded(_ change: (String) -> Void, afterChecks: ((String) -> String)? = nil) -> (status: Int32?, moved: Bool, base: String) {
            let root = base + "/guard-\(UUID().uuidString.prefix(6))"
            try? fm.createDirectory(atPath: root + "/Trash", withIntermediateDirectories: true)
            try? fm.createDirectory(atPath: root + "/folder/item/inside", withIntermediateDirectories: true)
            let physical = MacTweaksStorage.resolved(root + "/folder") ?? ""
            change(root)
            var move = MacTweaksStorage.guardedMove(root + "/folder/item", to: root + "/Trash/item", trash: root + "/Trash", physicalParent: physical)
            if let afterChecks {
                move = move.replacingOccurrences(of: "; then /bin/mv -n ", with: "; then \(afterChecks(root)); /bin/mv -n ")
            }
            let run = CleanDevMacEngine.run("/bin/sh", ["-c", MacTweaksStorage.adminScript([move], tag: tag)], timeout: 10)
            let moved = !fm.fileExists(atPath: root + "/folder/item") && fm.fileExists(atPath: root + "/Trash/item/inside")
            return (MacTweaksStorage.batchResults(run.output, tag: tag)[1]?.status, moved, root)
        }
        let plain = guarded { _ in }
        assertTrue(plain.status == 0 && plain.moved, "The guarded mv moves an item into the Trash")
        let occupied = guarded { root in try? fm.createDirectory(atPath: root + "/Trash/item", withIntermediateDirectories: true) }
        assertTrue(occupied.status == 1 && !occupied.moved && fm.fileExists(atPath: occupied.base + "/folder/item")
                   && !fm.fileExists(atPath: occupied.base + "/Trash/item/item"),
                   "A folder at its Trash name stops it, where mv -n alone would have moved the item inside")
        let linkedTrash = guarded { root in
            try? fm.removeItem(atPath: root + "/Trash")
            try? fm.createDirectory(atPath: root + "/elsewhere", withIntermediateDirectories: true)
            try? fm.createSymbolicLink(atPath: root + "/Trash", withDestinationPath: root + "/elsewhere")
        }
        assertTrue(linkedTrash.status == 1 && fm.fileExists(atPath: linkedTrash.base + "/folder/item"), "A Trash that became a symlink stops it")
        let linkedItem = guarded { root in
            try? fm.removeItem(atPath: root + "/folder/item")
            try? fm.createSymbolicLink(atPath: root + "/folder/item", withDestinationPath: root + "/Trash")
        }
        assertTrue(linkedItem.status == 1, "An item that became a symlink stops it")
        // The item's folder swapped for a symlink to a folder holding a same-named entry.
        let swapped = guarded { root in
            try? fm.moveItem(atPath: root + "/folder", toPath: root + "/folder.real")
            try? fm.createDirectory(atPath: root + "/decoy/item/inside", withIntermediateDirectories: true)
            try? fm.createSymbolicLink(atPath: root + "/folder", withDestinationPath: root + "/decoy")
        }
        assertTrue(swapped.status == 1 && !fm.fileExists(atPath: swapped.base + "/Trash/item")
                   && fm.fileExists(atPath: swapped.base + "/decoy/item/inside") && fm.fileExists(atPath: swapped.base + "/folder.real/item/inside"),
                   "A folder swapped for a symlink to a look-alike stops it: neither the decoy nor the real item moves")
        // The same swap once the checks have passed, just before mv: root still moves the entry
        // from the folder it verified (now folder.real), never the decoy's same-named one.
        let swappedLater = guarded({ root in
            try? fm.createDirectory(atPath: root + "/decoy/item", withIntermediateDirectories: true)
            fm.createFile(atPath: root + "/decoy/item/decoy-only", contents: Data())
        }, afterChecks: { root in
            let quoted = MacTweaksStorage.shellQuote
            return "/bin/mv \(quoted(root + "/folder")) \(quoted(root + "/folder.real")) && /bin/ln -s \(quoted(root + "/decoy")) \(quoted(root + "/folder"))"
        })
        assertTrue(swappedLater.status == 0 && fm.fileExists(atPath: swappedLater.base + "/Trash/item/inside")
                   && !fm.fileExists(atPath: swappedLater.base + "/folder.real/item") && fm.fileExists(atPath: swappedLater.base + "/decoy/item/decoy-only")
                   && (try? fm.destinationOfSymbolicLink(atPath: swappedLater.base + "/folder")) == swappedLater.base + "/decoy",
                   "A folder swapped after the checks changes nothing: the verified folder's item goes to the Trash, the decoy's stays")
        fm.createFile(atPath: base + "/kept", contents: Data("old".utf8))
        fm.createFile(atPath: base + "/three", contents: Data("new".utf8))
        _ = CleanDevMacEngine.run("/bin/sh", ["-c", MacTweaksStorage.adminScript(["/bin/mv -n '\(base)/three' '\(base)/kept'"], tag: tag)], timeout: 10)
        assertEqual(try? String(contentsOfFile: base + "/kept", encoding: .utf8), "old", "mv -n never overwrites what is in the Trash")

        // Names unique in the Trash and within the batch, ignoring case as the disk does.
        fm.createFile(atPath: base + "/b/Install macOS.app", contents: Data())
        var taken = Set<String>()
        let first = MacTweaksStorage.uniqueTrashName("Install macOS.app", in: base + "/b", taken: &taken)
        let second = MacTweaksStorage.uniqueTrashName("install macos.app", in: base + "/b", taken: &taken)
        let third = MacTweaksStorage.uniqueTrashName("Logic", in: base + "/b", taken: &taken)
        assertEqual([first, second, third], ["Install macOS 2.app", "install macos 3.app", "Logic"], "Trash names are unique, in the folder and the batch")

        // The pty's verdict, from synthetic transcripts: the marker alone decides.
        let m = "__LS_ROOT_5E1F"
        func judge(_ transcript: String, _ status: Int32 = 0) -> QuickActionsProvider.TouchIDRun {
            QuickActionsProvider.touchIDVerdict(transcript: transcript, marker: m, status: status)
        }
        assertEqual(judge("Password:"), .notStarted, "sudo asking for a password: never started, the dialog may run it")
        assertEqual(judge("", -1), .notStarted, "Touch ID timing out: never started")
        assertEqual(judge("sudo: hoang is not in the sudoers file.\r\n", 1), .notStarted, "sudo refusing: never started")
        assertEqual(judge("__LS_ROOT_0THER\r\nout\r\n"), .notStarted, "Another run's marker is not this one's")
        assertEqual(judge("\(m)\r\nfirst\r\nsecond\r\n"), .ran(status: 0, output: "first\nsecond\n"), "The marker: it ran, its output after it")
        assertEqual(judge("\(m)\r\nmv: rename a to b: Operation not permitted\r\n", 1),
                    .ran(status: 1, output: "mv: rename a to b: Operation not permitted\n"),
                    "A failure right after starting, seen once the pty is read to the end: it ran, and is never run again")
        assertEqual(judge("\(m)\r\nmv: Password: here: No such file\r\n", 1), .ran(status: 1, output: "mv: Password: here: No such file\n"),
                    "Password: after the marker is the command's own output")
        assertEqual(judge("Password:\r\n\(m)\r\n"), .ran(status: 0, output: ""), "Whatever came before, the marker means it ran")
        assertEqual(judge("\(m)\r\nlong job\r\n", 15), .ran(status: 15, output: "long job\n"), "Stopped after it started, it still ran")
        assertEqual(QuickActionsProvider.markedCommand("exit 0", marker: m), "printf '%s%s\\n' '__LS_RO' 'OT_5E1F'; exec </dev/null; exit 0",
                    "The marker is printed first, from two halves, then stdin leaves the pty")
        assertEqual(judge("Sorry, user hoang is not allowed to execute '/bin/sh -c \(QuickActionsProvider.markedCommand("x", marker: m))' as root.\r\n", 1),
                    .notStarted, "sudo echoing the command line holds no marker, so it is never taken for a start")
        assertEqual(QuickActionsProvider.appleScriptOutcome(number: -128, message: "User canceled."), .cancelled, "-128: the dialog was dismissed")
        assertEqual(QuickActionsProvider.appleScriptOutcome(number: 1, message: "first\rsecond"), .ran(status: 1, output: "first\nsecond"),
                    "A positive number is the script's exit status")
        assertEqual(QuickActionsProvider.appleScriptOutcome(number: -60007, message: "The administrator user name or password was incorrect."),
                    .refused("The administrator user name or password was incorrect."), "Anything else ran nothing")

        // The fallback rule itself: a run that started under Touch ID never reaches the dialog.
        let dialogCalls = ResultBox<Int>()
        dialogCalls.value = 0
        func decide(_ touchID: QuickActionsProvider.TouchIDRun, enabled: Bool = true) -> QuickActionsProvider.PrivilegedRun {
            QuickActionsProvider.privilegedScript("x", touchIDEnabled: enabled, touchID: { _ in touchID },
                                                  dialog: { _ in dialogCalls.value! += 1; return .ran(status: 0, output: "dialog") })
        }
        assertEqual(decide(.ran(status: 1, output: "mv: failed")), .ran(status: 1, output: "mv: failed"), "A started run that failed is final")
        assertEqual(decide(.ran(status: 0, output: "ok")), .ran(status: 0, output: "ok"), "...as is one that succeeded")
        assertEqual(dialogCalls.value, 0, "...and neither reached the password dialog")
        assertEqual(decide(.notStarted), .ran(status: 0, output: "dialog"), "A run that never started goes to the dialog")
        assertEqual(dialogCalls.value, 1, "...once")
        var touchIDAsked = false
        _ = QuickActionsProvider.privilegedScript("x", touchIDEnabled: false, touchID: { _ in touchIDAsked = true; return .notStarted },
                                                  dialog: { _ in .cancelled })
        assertTrue(!touchIDAsked, "Without Touch ID for sudo, the pty is never tried")
        var commandDialog = 0
        let failedCommand = QuickActionsProvider.privilegedCommand("x", touchIDEnabled: true, touchID: { _ in .ran(status: 1, output: "") },
                                                                   dialog: { _ in commandDialog += 1; return true })
        assertTrue(!failedCommand && commandDialog == 0, "executePrivilegedWithTouchID's rule: a started run with status 1 is false, no dialog")
        assertTrue(QuickActionsProvider.privilegedCommand("x", touchIDEnabled: true, touchID: { _ in .notStarted }, dialog: { _ in commandDialog += 1; return true })
                   && commandDialog == 1, "...and one that never started goes to the dialog")

        // A command that ignores SIGTERM is killed after the grace period: the wait ends.
        let stubborn = Process()
        stubborn.executableURL = URL(fileURLWithPath: "/bin/sh")
        stubborn.arguments = ["-c", "trap '' TERM; while :; do /bin/sleep 1; done"]
        try? stubborn.run()
        usleep(200_000)
        let stopStarted = Date()
        assertTrue(QuickActionsProvider.stop(stubborn, grace: 0.5) && !stubborn.isRunning,
                   "SIGTERM ignored, SIGKILL follows and the process is gone")
        assertTrue(Date().timeIntervalSince(stopStarted) >= 0.5, "...after the grace period, not before")

        // Reading the pty after exit ends, however long a child keeps writing to it.
        let flood = Process()
        flood.executableURL = URL(fileURLWithPath: "/usr/bin/yes")
        let floodPipe = Pipe()
        flood.standardOutput = floodPipe
        try? flood.run()
        usleep(100_000)
        let floodFD = floodPipe.fileHandleForReading.fileDescriptor
        _ = fcntl(floodFD, F_SETFL, fcntl(floodFD, F_GETFL, 0) | O_NONBLOCK)
        var drained = 0
        let drainStarted = Date()
        QuickActionsProvider.drain(floodFD, seconds: 1, limit: Int.max) { drained += $0.count }
        let drainSeconds = Date().timeIntervalSince(drainStarted)
        flood.terminate()
        flood.waitUntilExit()
        assertTrue(drained > 0 && drainSeconds < 2, "The drain stops after its time, with a writer that never stops (\(String(format: "%.1f", drainSeconds)) s)")
        fm.createFile(atPath: base + "/big", contents: Data(repeating: 0x61, count: 1_000_000))
        let bigFD = open(base + "/big", O_RDONLY)
        var capped = 0
        QuickActionsProvider.drain(bigFD, seconds: 10, limit: 100_000) { capped += $0.count }
        close(bigFD)
        assertTrue(capped >= 100_000 && capped < 104_096 + 1, "...or once it has read its limit (\(capped) bytes)")

        print("✅ MacTweaks administrator batch passed all tests!\n")
    }

    // MARK: Test 45: no xcrun, and no simulator row with the Command Line Tools alone

    static func testMacTweaksWithoutDeveloperTools() {
        print("Testing MacTweaks without developer tools...")
        let (fx, unavailable, _) = stockMacTweaksFixture("clt")
        let commandLineTools = fx.base + "/CommandLineTools"
        try? FileManager.default.createDirectory(atPath: commandLineTools + "/usr/bin", withIntermediateDirectories: true)
        fx.write("developer-dir", commandLineTools + "\n")
        let rows = MacTweaksStorage.scan(fx.environment)
        assertTrue(!rows.contains { $0.id == "simulators" }, "With the Command Line Tools alone there is no simulator row")
        assertEqual(fx.programsRun.filter { $0.contains("simctl") }, [], "...simctl is never looked for elsewhere")
        assertTrue(fx.programsRun.allSatisfy { !$0.contains("xcrun") }, "...and xcrun never runs")
        try? FileManager.default.removeItem(atPath: fx.base + "/developer-dir")
        assertTrue(!MacTweaksStorage.scan(fx.environment, only: ["simulators"]).contains { $0.id == "simulators" },
                   "No developer folder at all: no row either")

        // A simulator row whose simctl has gone by the time it applies.
        fx.write("developer-dir", fx.developer + "\n")
        let offered = MacTweaksStorage.scan(fx.environment, only: ["simulators"])
        assertEqual(offered.first?.items.map(\.target), [unavailable], "(offered while simctl is there)")
        fx.write("developer-dir", commandLineTools + "\n")
        fx.clearRecords()
        let result = MacTweaksStorage.apply(offered, environment: fx.environment)
        assertEqual(result.receipt.problems, ["Unavailable simulators stay: simctl is no longer where Xcode keeps it."],
                    "simctl gone: the simulators stay and the receipt says why")
        assertTrue(FileManager.default.fileExists(atPath: unavailable) && result.receipt.lines.isEmpty,
                   "...and nothing is counted as deleted, though a rescan without simctl would see none")
        assertEqual(result.rescanned.first?.items.map(\.target), [unavailable], "...so the row stays offered")
        assertTrue(fx.programsRun.allSatisfy { !$0.contains("xcrun") } && fx.adminScripts.isEmpty, "...still no xcrun, and no prompt")
        assertEqual(MacTweaksProvider.Environment.live.xcodeSelect, "/usr/bin/xcode-select", "The live engine asks xcode-select itself")
        assertEqual(MacTweaksProvider.Environment.live.tmutil, "/usr/bin/tmutil", "...and runs tmutil from /usr/bin")
        let source = (try? String(contentsOfFile: "Sources/Lightspot/Core/MacTweaksStorage.swift", encoding: .utf8)) ?? ""
        assertTrue(!source.isEmpty && !source.contains("\"/usr/bin/xcrun\""), "The engine has no path to xcrun to run")

        print("✅ MacTweaks without developer tools passed all tests!\n")
    }

    // MARK: Test 46: sections, the search row, and the scan → apply state machine

    static func testMacTweaksProvider() {
        print("Testing MacTweaksProvider...")
        // Apple Intelligence where this Mac has it: Apple silicon and a macOS with one of its features.
        assertEqual(MacTweaksSection.built, MacTweaksSection.sections(appleIntelligence: Catalog.hasAppleSilicon && !Catalog.availableFeatures.isEmpty),
                    "Free Up Space, Settings and Background Items are built everywhere, Apple Intelligence where this Mac has it")
        assertEqual(MacTweaksSection.allCases.map(\.title), ["Free Up Space", "Apple Intelligence", "Settings", "Background Items"],
                    "All four sections are modelled, in tab order")
        assertTrue(MacTweaksSection.allCases.allSatisfy { !$0.symbol.isEmpty }, "...each with an SF Symbol")
        assertTrue(MacTweaksSection.built.allSatisfy { MacTweaksProvider.engine(for: $0, environment: MacTweaksFixture("engines").environment) != nil },
                   "Every built section has an engine")

        for (bytes, shown) in [(Int64(999_499), "999 KB"), (999_500, "1 MB"), (999_499_999, "999 MB"), (999_500_000, "1.0 GB"),
                               (16_300_000_000, "16.3 GB"), (1, "1 KB")] {
            assertEqual(MacTweaksProvider.size(bytes), shown, "\(bytes) bytes show as \(shown)")
        }

        // The search row: static keywords and the last scan's total; never a bare word or an
        // app's name that another row answers to.
        let (fx, _, _) = stockMacTweaksFixture("provider")
        let provider = MacTweaksProvider(environment: fx.environment)
        func score(_ query: String) -> Double? { provider.search(SearchQuery(query)).first?.score }
        assertEqual(score("mac tweaks"), 100, "The name is exact")
        for query in ["free up space", "tweaks", "debloat", "time machine snapshots", "ipsw", "app caches", "remove garageband"] {
            assertEqual(score(query), 95, "'\(query)' is an exact keyword")
        }
        for query in ["storage", "clean", "dock"] {
            assertEqual(score(query), nil, "'\(query)' belongs to another row")
        }
        for app in ["pages", "garageband", "keynote", "numbers", "imovie"] {
            assertTrue((score(app) ?? 0) < 85, "Typing '\(app)' leaves the app itself first (\(score(app) ?? 0))")
        }
        assertEqual(score("free up space"), CleanDevMacProvider.shared.search(SearchQuery("free up space")).first?.score,
                    "Mac Tweaks and Clean Dev Mac tie on 'free up space'; SearchEngine asks Mac Tweaks first")
        let row = provider.search(SearchQuery("mac tweaks")).first
        assertEqual(row?.subtitle, "Free up space and tidy macOS", "Before a scan the row says what it does")
        if case .runQuickAction(let script, let usesOsascript) = row?.action {
            assertTrue(script == MacTweaksProvider.openScript && !usesOsascript, "The row opens the overlay and runs nothing itself")
        } else {
            assertTrue(false, "The row's action is Mac Tweaks' sentinel")
        }
        assertEqual(SearchHistoryManager.persistableSubtitle(itemId: MacTweaksProvider.resultID, subtitle: "16.3 GB you can free"),
                    MacTweaksProvider.fixedSubtitle, "Search history never keeps a scan's sizes")

        // The state machine: open scans, a recent scan stands, an old one is scanned again.
        func wait(_ done: (MacTweaksProvider.SectionState) -> Bool) -> MacTweaksProvider.SectionState {
            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline {
                let state = provider.snapshot[.freeUpSpace]
                if done(state) { return state }
                usleep(10_000)
            }
            print("❌ FAIL: Mac Tweaks never got there; it is at \(provider.snapshot[.freeUpSpace].phase)")
            exit(1)
        }
        assertEqual(provider.snapshot[.freeUpSpace].phase, .idle, "A new provider has not scanned")
        provider.open(.freeUpSpace)
        let ready = wait { $0.phase == .ready }
        assertEqual(ready.generation, 1, "Opening scans")
        assertEqual(provider.snapshot.freeableBytes, MacTweaksProvider.freeableBytes(ready.rows), "...and keeps the total for the row")
        assertEqual(provider.search(SearchQuery("tweaks")).first?.subtitle,
                    "\(MacTweaksProvider.size(MacTweaksProvider.freeableBytes(ready.rows))) you can free", "The row shows it")
        provider.open(.freeUpSpace)
        assertEqual(provider.snapshot[.freeUpSpace].generation, 1, "Opening again within five minutes reuses the scan")
        provider.overlayClosed()
        assertEqual(provider.snapshot[.freeUpSpace].rows, ready.rows, "Closing keeps a scan that still stands")
        fx.advanceClock(6 * 60)
        provider.overlayClosed()
        let dropped = provider.snapshot
        assertTrue(dropped[.freeUpSpace].rows.isEmpty && dropped[.freeUpSpace].phase == .idle, "Closing drops an old scan's paths and sizes")
        assertEqual(dropped.freeableBytes, MacTweaksProvider.freeableBytes(ready.rows), "...keeping only the row's total")
        provider.open(.freeUpSpace)
        let again = wait { $0.phase == .ready && $0.generation == 2 }
        assertEqual(again.rows.map(\.id), ready.rows.map(\.id), "Opening after that scans again")

        // Applying: only from a scan, only rows that aren't links; the receipt stands.
        provider.apply(.freeUpSpace, ids: ["clean-dev-mac"])
        assertEqual(provider.snapshot[.freeUpSpace].phase, .ready, "A link row is never applied")
        provider.apply(.freeUpSpace, ids: ["installers", "caches"])
        let finished = wait { $0.phase == .finished }
        assertTrue(finished.receipt?.headline.hasPrefix("Freed ") == true, "Applying ends on a receipt")
        assertEqual(finished.rows.map(\.id), again.rows.map(\.id).filter { $0 != "installers" && $0 != "caches" },
                    "...with the applied rows scanned again: emptied, they are gone")
        assertTrue(!FileManager.default.fileExists(atPath: fx.root + "/Applications/Install macOS Sequoia.app"), "...having moved what was ticked")
        assertTrue(FileManager.default.fileExists(atPath: fx.root + "/Applications/GarageBand.app"), "...and nothing else")
        provider.apply(.freeUpSpace, ids: ["imovie"])
        assertEqual(provider.snapshot[.freeUpSpace].phase, .finished, "A finished scan is never applied again")
        provider.open(.freeUpSpace)
        assertEqual(provider.snapshot[.freeUpSpace].phase, .finished, "Reopening soon after shows the receipt")
        provider.overlayClosed()
        let afterReceipt = provider.snapshot[.freeUpSpace]
        assertTrue(afterReceipt.rows.isEmpty && afterReceipt.receipt == finished.receipt, "Closing drops the rows behind a receipt, not the receipt")
        provider.startScan(.freeUpSpace, force: true)
        let rescanned = wait { $0.phase == .ready && $0.generation == 3 }
        assertTrue(rescanned.receipt == nil, "↵ on the receipt scans again")

        // The plan's closing sentences.
        func notes(_ ids: [String]) -> [String] { provider.planNotes(.freeUpSpace, rows: again.rows.filter { ids.contains($0.id) }) }
        assertEqual(notes(["installers"]), ["Files go to the Trash."], "Files go to the Trash")
        assertEqual(notes(["installers", "simulators", "snapshots"]),
                    ["Files go to the Trash.", "Simulators and snapshots are deleted right away.", "macOS may ask for Touch ID or your password."],
                    "Simulators and snapshots are deleted right away, and snapshots may need Touch ID or the password")
        assertEqual(notes(["simulators"]), ["Simulators are deleted right away."], "No password for simulators alone")

        print("✅ MacTweaksProvider passed all tests!\n")
    }
}

// MARK: - Apple Intelligence (Mac Tweaks phase 2)

/// A fake Mac for the Apple Intelligence section: the marker, other profiles' forced keys, the
/// asset inventory, the reset outcomes, a fake clock and a cancel flag. Nothing here touches the
/// asset service, installs or removes a profile, or runs `profiles`.
final class AIFixture: @unchecked Sendable {
    var installed = MacTweaksProfile.Installed()
    var removeMacAI = false
    var inventory: AssetInventory?
    var inventoryCalls = 0
    /// Outcomes a set's reset returns in turn (for lock retries); default `.done`.
    var resetQueues: [String: [AssetResetOutcome]] = [:]
    /// Zero a set's bytes when its reset returns `.done`. Off for the delayed-deletion test.
    var autoZeroOnReset = true
    /// Runs after each reset, for tests that change the world then.
    var afterReset: ((String) -> Void)?
    var forced: [String: Bool] = [:]
    var bools: [String: Bool] = [:]
    var presented: [MacTweaksProfile.Contents] = []
    var presentError: Error?
    var adminScripts: [String] = []
    var adminAnswer = QuickActionsProvider.PrivilegedRun.ran(status: 0, output: "")
    /// Whether a batch that runs removes Lightspot's profile.
    var adminRemovesProfile = true
    var deviceManagementOpened = 0
    var profileFileRemovals = 0
    var waitStarts = 0
    var resetCalls: [String] = []
    /// What happened, in order: "present", "approved", "reset:<set>".
    var events: [String] = []
    var clock = Date(timeIntervalSince1970: 1_700_000_000)
    var sleepLog: [TimeInterval] = []
    var onSleep: ((Int) -> Void)?
    var cancelled = false
    /// A wait that never ends would hang the run: past this many sleeps the fixture cancels the
    /// wait, and the test sees the overrun.
    var sleepGuard = 2_000
    /// The fake home, where an apply writes its receipts log: one per fixture, removed with it.
    let home = NSTemporaryDirectory() + "lightspot-ai-\(getpid())-\(UUID().uuidString.prefix(8))"

    deinit { try? FileManager.default.removeItem(atPath: home) }

    var sleepCount: Int { sleepLog.count }
    static let allIDs = Set(Catalog.availableFeatures.map(\.id))

    func zero(_ set: String) {
        guard let inv = inventory else { return }
        inventory = AssetInventory(available: inv.available, sets: inv.sets.map {
            $0.name == set ? AssetSetInfo(name: $0.name, known: $0.known, assetType: $0.assetType, bytes: 0) : $0
        })
    }

    /// The owner approves a presented profile: its marker is now what that profile carries.
    func approve(_ contents: MacTweaksProfile.Contents) {
        installed = MacTweaksProfile.Installed(on: true, ai: contents.ai != nil, kept: contents.ai ?? [],
                                               tweaks: contents.tweaks, features: Self.allIDs)
        events.append("approved")
    }

    var environment: MacTweaksProvider.Environment {
        var env = MacTweaksProvider.Environment(home: home)
        env.now = { [self] in clock }
        env.runAdmin = { [self] script in
            adminScripts.append(script)
            if case .ran = adminAnswer, adminRemovesProfile { installed = MacTweaksProfile.Installed() }
            return adminAnswer
        }
        var ai = MacTweaksIntelligence.Environment.inert
        ai.assetInventory = { [self] in inventoryCalls += 1; return inventory }
        ai.resetAssetSet = { [self] set in
            resetCalls.append(set)
            events.append("reset:\(set)")
            var queue = resetQueues[set] ?? []
            let outcome = queue.isEmpty ? .done : queue.removeFirst()
            resetQueues[set] = queue
            if outcome == .done && autoZeroOnReset { zero(set) }
            afterReset?(set)
            return outcome
        }
        ai.profileInstalled = { [self] in installed }
        ai.removeMacAIInstalled = { [self] in removeMacAI }
        ai.prefForced = { [self] domain, key in forced["\(domain)|\(key)"] ?? false }
        ai.prefBool = { [self] domain, key in bools["\(domain)|\(key)"] }
        ai.presentProfile = { [self] contents in
            if let presentError { throw presentError }
            presented.append(contents)
            events.append("present")
        }
        ai.removeProfileFile = { [self] in profileFileRemovals += 1; events.append("file-removed") }
        ai.openDeviceManagement = { [self] in deviceManagementOpened += 1 }
        ai.osVersion = { (26, 7) }
        ai.sleep = { [self] seconds in
            sleepLog.append(seconds)
            clock = clock.addingTimeInterval(seconds)
            if sleepLog.count >= sleepGuard { cancelled = true }
            onSleep?(sleepLog.count)
        }
        ai.waiting = { [self] on in if on { waitStarts += 1 } }
        ai.isCancelled = { [self] in cancelled }
        env.intelligence = ai
        return env
    }
}

/// Records the bridge's resets, which a value-type fake can't keep.
final class ResetRecorder: @unchecked Sendable {
    var calls: [String] = []
}

/// A fake UAF bridge for the helper tests: no framework is touched.
struct FakeAssetBridge: AssetBridging {
    var isAvailable = true
    var typesBySet: [String: String] = [:]
    var bytesByType: [String: Int64]? = [:]
    var holds: Set<String> = []
    var operationOK = true
    var resetResult: AssetResetOutcome = .done
    var recorder: ResetRecorder?

    func available() -> Bool { isAvailable }
    func assetType(of setName: String) -> String? { typesBySet[setName] }
    func inventoryBytes() -> [String: Int64]? { isAvailable ? bytesByType : nil }
    func folderHoldsFiles(assetType: String) -> Bool { holds.contains(assetType) }
    func operationSupported() -> Bool { operationOK }
    func reset(set: String, timeout: TimeInterval) -> AssetResetOutcome { recorder?.calls.append(set); return resetResult }
}

extension TestRunner {
    static func runIntelligenceTests() {
        testIntelligenceCatalog()
        testIntelligenceState()
        testIntelligenceProfile()
        testAssetServiceHelper()
        testAssetServiceClient()
        testIntelligenceScan()
        testIntelligencePlan()
        testIntelligenceApply()
        testIntelligenceWaits()
        testIntelligenceProvider()
        // Fixtures whose own closures (onSleep, afterReset) keep them alive never reach deinit:
        // remove every fake home this run made.
        let temp = NSTemporaryDirectory()
        for name in (try? FileManager.default.contentsOfDirectory(atPath: temp)) ?? [] where name.hasPrefix("lightspot-ai-\(getpid())-") {
            try? FileManager.default.removeItem(atPath: temp + name)
        }
        assertTrue(!((try? FileManager.default.contentsOfDirectory(atPath: temp)) ?? []).contains { $0.hasPrefix("lightspot-ai-\(getpid())-") },
                   "The Apple Intelligence tests leave nothing in the temp folder")
    }

    /// An inventory where every catalog set is known with the given bytes, minus `retired`;
    /// `unknownSizes` is an inventory call that failed while the service is up.
    static func aiInventory(available: Bool = true, retired: Set<String> = [], bytes: [String: Int64] = [:],
                            unknownSizes: Bool = false) -> AssetInventory {
        guard available else { return AssetInventory(available: false, sets: []) }
        return AssetInventory(available: true, sets: Catalog.modelSets.map { set in
            let known = !retired.contains(set.name)
            return AssetSetInfo(name: set.name, known: known, assetType: known ? set.assetType : nil,
                                bytes: unknownSizes ? nil : (bytes[set.name] ?? 0))
        })
    }

    /// What macOS 26.7.2 reported: every set known but Spatial Photos', all at 0 bytes. A fixture:
    /// no test reads this Mac's own inventory, which changes with the macOS version.
    static let spatialRetiredInventory = aiInventory(retired: [Catalog.spatialModels])

    /// What macOS 27.2 reported: Spatial Photos' set known again, and the models downloaded.
    static let downloadedInventory = aiInventory(bytes: [Catalog.foundationModels: 7_350_000_000,
                                                         Catalog.visualModels: 101_000_000,
                                                         Catalog.spatialModels: 502_000_000])

    /// What a profile forces, by domain ("(restrictions)" for the restriction keys).
    static func profileDomains(_ contents: MacTweaksProfile.Contents) -> [String: [String: Any]] {
        guard let data = try? MacTweaksProfile.data(contents),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return [:] }
        var out: [String: [String: Any]] = [:]
        for payload in plist["PayloadContent"] as? [[String: Any]] ?? [] {
            if payload["PayloadType"] as? String == "com.apple.applicationaccess" {
                out["(restrictions)"] = payload.filter { $0.key.hasPrefix("allow") }
                continue
            }
            for (domain, value) in payload["PayloadContent"] as? [String: Any] ?? [:] {
                let forced = ((value as? [String: Any])?["Forced"] as? [[String: Any]])?.first?["mcx_preference_settings"] as? [String: Any]
                out[domain] = forced ?? [:]
            }
        }
        return out
    }

    /// The scan's changeable feature rows: what the overlay ticks by default.
    static func featureRows(_ fx: AIFixture) -> [MacTweaksRow] {
        MacTweaksIntelligence.scan(fx.environment, inventory: fx.inventory).filter { !$0.readOnly && !MacTweaksIntelligence.isActionRow($0.id) }
    }

    // MARK: Catalog

    static func testIntelligenceCatalog() {
        print("Testing Apple Intelligence catalog...")
        assertEqual(Set(Catalog.setsToRemove(keeping: [])), Set(Catalog.availableModelSets.map(\.name)),
                    "Off removes every model set this macOS has")
        let keptWriting = Catalog.setsToRemove(keeping: ["writing-tools"])
        assertTrue(!keptWriting.contains(Catalog.foundationModels) && keptWriting.contains(Catalog.visualModels),
                   "A kept feature keeps the models it needs, and only those")
        assertTrue(Catalog.setsToRemove(keeping: Set(Catalog.availableFeatures.map(\.id))).isEmpty,
                   "Keeping everything removes nothing")
        assertTrue(Catalog.features.allSatisfy { $0.modelSets.allSatisfy { Catalog.modelSet($0) != nil } },
                   "Every model set a feature names is in the catalog")
        assertEqual(Set(Catalog.features.map(\.id)).count, Catalog.features.count, "Feature names are unique")
        assertTrue(Catalog.availableModelSets.allSatisfy { set in Catalog.availableFeatures.contains { $0.modelSets.contains(set.name) } },
                   "Only model sets a feature needs are offered")
        let mdmOnly: Set<String> = ["allowedExternalIntelligenceWorkspaceIDs", "allowSafariPrivateBrowsing", "forceBypassScreenCaptureAlert"]
        assertTrue(mdmOnly.isDisjoint(with: Catalog.features.flatMap(\.restrictions)), "No key needs an MDM server")
        // m14: Siri's deciding preference is Assistant Enabled.
        assertEqual(Catalog.feature("siri")?.deciding, "Assistant Enabled", "Siri reads off from Assistant Enabled")
        // m9: no supported feature before 15.1, so no section there; Intel Macs have none either.
        assertTrue(Catalog.availableFeatures(os: (14, 6)).isEmpty && Catalog.availableFeatures(os: (15, 0)).isEmpty,
                   "macOS 14 and 15.0 have no Apple Intelligence feature")
        assertTrue(!Catalog.availableFeatures(os: (15, 1)).isEmpty, "...15.1 has some")
        assertEqual(MacTweaksSection.sections(appleIntelligence: false), [.freeUpSpace, .settings, .backgroundItems], "Without a feature the section is hidden")
        assertEqual(MacTweaksSection.sections(appleIntelligence: true), [.freeUpSpace, .appleIntelligence, .settings, .backgroundItems],
                    "...and shown with one")
        // Nits: the copy is accurate.
        assertTrue(!(Catalog.feature("image-playground")?.detail ?? "").contains("removes it"), "Image Playground is disabled, not removed")
        assertTrue(!(Catalog.feature("siri")?.detail ?? "").contains("model is removed"), "Siri's detail promises no model removal")
        print("✅ Apple Intelligence catalog passed!\n")
    }

    // MARK: Feature state

    static func testIntelligenceState() {
        print("Testing Apple Intelligence feature state...")
        let fx = AIFixture()
        let siri = Catalog.feature("siri")!
        let writing = Catalog.feature("writing-tools")!
        let mail = Catalog.feature("mail")!
        let cleanUp = Catalog.feature("photos-clean-up")!
        let all = AIFixture.allIDs
        func state(_ f: Feature, inventory: AssetInventory? = nil) -> FeatureState {
            MacTweaksIntelligence.state(f, inventory: inventory, env: fx.environment, ours: fx.installed)
        }
        // Siri is off because Assistant Enabled is false, though the menu prefs are unset (B1).
        fx.bools["com.apple.assistant.support|Assistant Enabled"] = false
        assertEqual(state(siri), .off, "Siri shows off when Assistant Enabled is false")
        fx.bools["com.apple.assistant.support|Assistant Enabled"] = true
        assertEqual(state(siri), .on, "...and on when it is true")
        // m14: a secondary preference alone never makes Siri read off.
        fx.bools = ["com.apple.Siri|StatusMenuVisible": false, "com.apple.Siri|VoiceTriggerUserEnabled": false]
        assertEqual(state(siri), .on, "Siri's menu and voice prefs alone don't make it read off")
        fx.bools = [:]

        // M4: any key another profile forces makes the feature Managed, whatever its value.
        fx.forced["com.apple.applicationaccess|allowWritingTools"] = true
        fx.bools["com.apple.applicationaccess|allowWritingTools"] = false
        assertEqual(state(writing), .managed, "A key another profile forces off is Managed")
        fx.bools["com.apple.applicationaccess|allowWritingTools"] = true
        assertEqual(state(writing), .managed, "...and so is one it forces on")
        fx.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: [], features: all)
        fx.bools["com.apple.applicationaccess|allowWritingTools"] = false
        assertEqual(state(writing), .lockedOff, "Locked off when Lightspot's own profile forces it off")
        fx.bools["com.apple.applicationaccess|allowWritingTools"] = true
        assertEqual(state(writing), .managed, "...but Managed when the value isn't Lightspot's off")
        fx.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: ["writing-tools"], features: all)
        fx.bools["com.apple.applicationaccess|allowWritingTools"] = false
        assertEqual(state(writing), .managed, "...or when Lightspot's profile keeps the feature")
        fx.installed = MacTweaksProfile.Installed()
        // Siri forced only partly by another profile.
        fx.forced = ["com.apple.applicationaccess|allowAssistant": true]
        fx.bools = ["com.apple.applicationaccess|allowAssistant": false]
        assertEqual(state(siri), .managed, "A feature another profile forces only partly is Managed")
        fx.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: [], features: all)
        assertEqual(state(siri), .managed, "...even under Lightspot's profile, which forces every key")
        fx.installed = MacTweaksProfile.Installed()
        fx.forced = [:]; fx.bools = [:]

        // m10: Mail's domain can't be read, so only a forced value counts.
        fx.bools["group.com.apple.mail|DisableAutomaticMessageSummarization"] = true
        fx.bools["group.com.apple.mail|PersonalizedSmartReplies"] = false
        assertEqual(state(mail), .on, "Mail's own (unreadable) values never make it read off")
        fx.forced["group.com.apple.mail|DisableAutomaticMessageSummarization"] = true
        assertEqual(state(mail), .managed, "...a value another profile forces there makes it Managed")
        fx.forced = [:]; fx.bools = [:]

        // A model-only feature follows its models.
        assertEqual(state(cleanUp, inventory: aiInventory(bytes: [Catalog.cleanUpModels: 1_000])), .on, "A model-only feature is on while its models are on disk")
        assertEqual(state(cleanUp, inventory: aiInventory()), .off, "...off when its models are 0")
        assertEqual(state(cleanUp, inventory: aiInventory(available: false)), .unknown, "...unknown when the service didn't answer")
        assertEqual(state(cleanUp, inventory: aiInventory(unknownSizes: true)), .unknown, "...and when its size couldn't be read")
        fx.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: [], features: all)
        assertEqual(state(cleanUp, inventory: aiInventory()), .lockedOff, "...locked off when Lightspot's profile blocks its download")
        print("✅ Apple Intelligence feature state passed!\n")
    }

    // MARK: Profile

    static func testIntelligenceProfile() {
        print("Testing Apple Intelligence profile...")
        do {
            let plist = try PropertyListSerialization.propertyList(from: MacTweaksProfile.data(.init(ai: [], tweaks: [])), format: nil) as! [String: Any]
            assertEqual(plist["PayloadIdentifier"] as? String, "com.lightspot.app.tweaks", "The profile's identifier")
            assertEqual(plist["PayloadScope"] as? String, "System", "It is System scope (every account)")
            let payloads = plist["PayloadContent"] as! [[String: Any]]
            let restrictions = payloads.first { $0["PayloadType"] as? String == "com.apple.applicationaccess" }!
            assertTrue(restrictions["allowAssistant"] as? Bool == false && restrictions["allowWritingTools"] as? Bool == false,
                       "It turns Siri and Writing Tools off")
            let all = profileDomains(.init(ai: [], tweaks: []))
            let block = all[MacTweaksProfile.downloadDomain] as? [String: String] ?? [:]
            assertEqual(block.count, Catalog.availableModelSets.count, "A download override per removed set")
            assertTrue(block.values.allSatisfy { $0 == MacTweaksProfile.blockedURL }, "...each pointing at the blocked URL")
            let uuids = payloads.compactMap { $0["PayloadUUID"] as? String } + [plist["PayloadUUID"] as! String]
            assertTrue(Set(uuids).count == uuids.count && MacTweaksProfile.uuid("a") == MacTweaksProfile.uuid("a"), "Payload UUIDs are unique and stable")

            // A kept feature's keys are absent; its model isn't blocked; a removed set's is.
            let keptWriting = profileDomains(.init(ai: ["writing-tools"], tweaks: []))
            assertTrue(keptWriting["(restrictions)"]?["allowWritingTools"] == nil && keptWriting["(restrictions)"]?["allowGenmoji"] as? Bool == false,
                       "A kept feature is left alone")
            let keptBlock = keptWriting[MacTweaksProfile.downloadDomain] ?? [:]
            assertTrue(keptBlock[MacTweaksProfile.downloadKey(Catalog.modelSet(Catalog.foundationModels)!)] == nil, "A kept feature's model isn't blocked")
            assertTrue(keptBlock[MacTweaksProfile.downloadKey(Catalog.modelSet(Catalog.visualModels)!)] != nil, "...but a removed set's model still is")
            // d2: keeping Siri leaves its preference payloads out, not only its restriction.
            let keptSiri = profileDomains(.init(ai: ["siri"], tweaks: []))
            assertTrue(keptSiri["com.apple.assistant.support"] == nil && keptSiri["com.apple.Siri"] == nil
                       && keptSiri["(restrictions)"]?["allowAssistant"] == nil,
                       "Keeping Siri leaves its preferences and its restriction out of the profile")
            // B2: a feature kept because it was hidden is never touched.
            let keptSpatial = profileDomains(.init(ai: ["spatial-photos"], tweaks: []))
            assertTrue(keptSpatial["com.apple.spatialphotosrelive"] == nil, "A kept (hidden) Spatial Photos isn't forced off")
            assertTrue((keptSpatial[MacTweaksProfile.downloadDomain] ?? [:])[MacTweaksProfile.downloadKey(Catalog.modelSet(Catalog.spatialModels)!)] == nil,
                       "...and its download isn't blocked")

            // Tweaks are preserved, and the marker reads back.
            // (Settings' tweak IDs: the marker records only tweaks the profile can build.)
            let marker = profileDomains(.init(ai: ["siri"], tweaks: ["analytics", "lookup-suggestions"]))[MacTweaksProfile.identifier] ?? [:]
            assertEqual(marker["tweaks"] as? String, "analytics,lookup-suggestions", "The profile records the tweaks it holds")
            let read = MacTweaksProfile.read(forced: true) { marker[$0] }
            assertTrue(read.on && read.ai && read.kept == ["siri"] && read.tweaks == ["analytics", "lookup-suggestions"], "The marker reads back to the contents that built it")
            assertEqual(read.features, Set(Catalog.availableFeatures.map(\.id)), "...with the features it was made for")

            // Stale detection: made before this macOS gained a feature.
            let ids = Set(Catalog.availableFeatures.map(\.id))
            assertTrue(MacTweaksProfile.Installed(on: true, ai: true, features: ids.subtracting(["siri"])).stale, "A profile missing a current feature is stale")
            assertTrue(!MacTweaksProfile.Installed(on: true, ai: true, features: ids).stale, "...and current when it has them all")
            assertTrue(MacTweaksProfile.read(forced: false) { _ in nil } == MacTweaksProfile.Installed(), "A missing marker reads as not installed")

            // m4: the removal is one step of the shared administrator batch, its status reported.
            let command = MacTweaksProfile.removeCommand()
            assertEqual(command, "'/usr/bin/profiles' remove -identifier 'com.lightspot.app.tweaks' -forced", "The removal command, quoted")
            let fakeBin = NSTemporaryDirectory() + "lightspot-ai-profiles-\(getpid())"
            try? FileManager.default.createDirectory(atPath: fakeBin, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(atPath: fakeBin) }
            FileManager.default.createFile(atPath: fakeBin + "/profiles", contents: Data("#!/bin/sh\necho \"profiles: $*\"\nexit 3\n".utf8),
                                           attributes: [.posixPermissions: 0o755])
            let tag = "__LS_profiletest"
            let batch = MacTweaksStorage.adminScript([MacTweaksProfile.removeCommand(profiles: fakeBin + "/profiles")], tag: tag)
            let ran = CleanDevMacEngine.run("/bin/sh", ["-c", batch], timeout: 10)
            let step = MacTweaksStorage.batchResults(ran.output, tag: tag)[1]
            assertTrue(ran.status == 0 && step?.status == 3, "The batch reports the step's own status (3), and exits 0")
            assertTrue(step?.output.contains("remove -identifier com.lightspot.app.tweaks -forced") == true, "...and what it printed")
        } catch { assertTrue(false, "the profile builds: \(error)") }
        print("✅ Apple Intelligence profile passed!\n")
    }

    // MARK: Helper

    static func testAssetServiceHelper() {
        print("Testing asset-service helper...")
        let recorder = ResetRecorder()
        let bridge = FakeAssetBridge(
            typesBySet: Dictionary(uniqueKeysWithValues: Catalog.modelSets.filter { $0.name != Catalog.spatialModels }.map { ($0.name, $0.assetType) }),
            bytesByType: [Catalog.modelSet(Catalog.foundationModels)!.assetType: 500],
            recorder: recorder)
        let inventory = AssetServiceHelper.inventory(bridge: bridge)
        assertTrue(inventory.available, "The helper reports the service available")
        assertEqual(inventory.sets.count, Catalog.modelSets.count, "One entry per catalog set")
        assertEqual(inventory.bytes(Catalog.foundationModels), 500, "It carries each set's bytes from the inventory")
        assertEqual(inventory.info(Catalog.spatialModels)?.known, false, "A set the service doesn't know is not known")
        assertEqual(inventory.info(Catalog.foundationModels)?.known, true, "...and a matching set is")
        // c2: a set the service describes with another asset type is not known either.
        var renamed = bridge; renamed.typesBySet[Catalog.codeModels] = "com.apple.MobileAsset.UAF.FM.CodeLMv2"
        assertEqual(AssetServiceHelper.inventory(bridge: renamed).info(Catalog.codeModels)?.known, false,
                    "A set whose asset type no longer matches is reported as not known")
        // M3: a failed inventory call leaves the sizes unknown, never 0.
        var noInventory = bridge; noInventory.bytesByType = nil
        let failed = AssetServiceHelper.inventory(bridge: noInventory)
        assertTrue(failed.available && failed.bytes(Catalog.foundationModels) == nil, "A failed inventory call reports sizes unknown, not 0")
        assertEqual(MacTweaksIntelligence.modelBytes(failed), nil, "...so the models' total is unknown")

        // The JSON it prints decodes to the same object.
        var printed = ""
        let code = AssetServiceHelper.run(["x", "--asset-service", "inventory"], bridge: bridge) { printed = $0 }
        assertEqual(code, 0, "inventory exits 0")
        assertEqual(try? JSONDecoder().decode(AssetInventory.self, from: Data(printed.utf8)), inventory, "The printed JSON decodes back to the inventory")
        let unknownJSON = AssetServiceHelper.encode(failed)
        assertEqual((try? JSONDecoder().decode(AssetInventory.self, from: Data(unknownJSON.utf8)))?.bytes(Catalog.foundationModels), nil,
                    "...and an unknown size stays unknown through JSON")
        assertEqual(AssetServiceHelper.run(["x", "--asset-service", "frobnicate"], bridge: bridge) { _ in }, 2, "An unknown verb exits 2")
        assertEqual(AssetServiceHelper.run(["x", "--asset-service", "reset"], bridge: bridge) { _ in }, 2, "A reset without a set exits 2")

        // Reset refusals, before any connection.
        assertEqual(AssetServiceHelper.reset(set: "", bridge: bridge), .refused("refusing an empty asset set request"), "An empty set is refused")
        if case .refused = AssetServiceHelper.reset(set: "com.example.nope", bridge: bridge) {} else { assertTrue(false, "An unknown set is refused") }
        var mismatch = bridge; mismatch.typesBySet[Catalog.foundationModels] = "com.apple.MobileAsset.UAF.FM.Different"
        if case .refused = AssetServiceHelper.reset(set: Catalog.foundationModels, bridge: mismatch) {} else { assertTrue(false, "A set whose type no longer matches is refused") }
        var noService = bridge; noService.operationOK = false
        if case .failed = AssetServiceHelper.reset(set: Catalog.foundationModels, bridge: noService) {} else { assertTrue(false, "No operation support fails, not refuses") }
        // RemoveMacAI's `present`: nothing on disk, nothing sent.
        recorder.calls = []
        assertEqual(AssetServiceHelper.reset(set: Catalog.visualModels, bridge: bridge), .notPresent, "A set with no bytes and no files gets no request")
        assertTrue(recorder.calls.isEmpty, "...the bridge is never asked")
        var leftovers = bridge; leftovers.holds = [Catalog.visualModels]
        assertEqual(AssetServiceHelper.reset(set: Catalog.visualModels, bridge: leftovers), .done, "A set whose folder holds files gets one")
        assertEqual(AssetServiceHelper.reset(set: Catalog.foundationModels, bridge: bridge), .done, "...and so does one with bytes")
        assertEqual(recorder.calls, [Catalog.visualModels, Catalog.foundationModels], "...each through the bridge")
        let unavailable = AssetServiceHelper.inventory(bridge: FakeAssetBridge(isAvailable: false))
        assertTrue(!unavailable.available && unavailable.sets.isEmpty, "An unavailable service reports available=false")
        // UAF.m's request: one set, its list an NSArray copy.
        let config = AssetServiceBridge.resetConfig(set: Catalog.foundationModels)
        let list = config["AssetSets"] as AnyObject
        assertTrue(config["Operation"] as? String == "ResetAssetSets" && list.isKind(of: NSArray.self)
                   && (list as? NSArray)?.count == 1 && !NSStringFromClass(type(of: list)).contains("Swift"),
                   "The reset config holds one set in a real NSArray")
        print("✅ asset-service helper passed!\n")
    }

    // MARK: Client

    static func testAssetServiceClient() {
        print("Testing asset-service client...")
        let dead = AssetServiceClient { _, _ in nil }
        assertTrue(dead.inventory() == nil, "A child that didn't answer gives no inventory")
        assertEqual(dead.reset("x"), .noAnswer, "...and a reset is no answer")
        let garbage = AssetServiceClient { _, _ in (0, "not json at all") }
        assertTrue(garbage.inventory() == nil, "Undecodable output gives no inventory")
        assertEqual(garbage.reset("x"), .noAnswer, "...and no answer")
        let failed = AssetServiceClient { _, _ in (1, AssetServiceHelper.encode(aiInventory())) }
        assertTrue(failed.inventory() == nil, "A non-zero exit gives no inventory")
        // e2: the same for a reset: good JSON from a child that exited 1 is no answer.
        let crashedReset = AssetServiceClient { _, _ in (1, AssetServiceHelper.encodeReset(.done)) }
        assertEqual(crashedReset.reset("x"), .noAnswer, "A reset that exits 1 counts as no answer, whatever it printed")
        final class Captured: @unchecked Sendable { var value: [String] = [] }
        let inventory = aiInventory(bytes: [Catalog.foundationModels: 42])
        let captured = Captured()
        let good = AssetServiceClient { args, _ in captured.value = args; return (0, "stray log line\n" + AssetServiceHelper.encode(inventory)) }
        assertEqual(good.inventory(), inventory, "Good JSON decodes, past a stray log line")
        assertEqual(captured.value, ["--asset-service", "inventory"], "The inventory verb is passed")
        let locked = AssetServiceClient { args, _ in captured.value = args; return (0, AssetServiceHelper.encodeReset(.locked)) }
        assertEqual(locked.reset("setX"), .locked, "A reset outcome decodes")
        assertEqual(captured.value, ["--asset-service", "reset", "setX"], "The reset verb and set are passed")
        assertEqual(AssetServiceClient { _, _ in (0, AssetServiceHelper.encodeReset(.notPresent)) }.reset("x"), .notPresent, "Not present decodes")

        // The live runner: Clean Dev Mac's, stdin from /dev/null, stopped past the timeout.
        let bin = NSTemporaryDirectory() + "lightspot-ai-helper-\(getpid())"
        try? FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: bin) }
        let quick = bin + "/quick", slow = bin + "/slow"
        FileManager.default.createFile(atPath: quick, contents: Data("#!/bin/sh\ncat >/dev/null\necho '\(AssetServiceHelper.encode(inventory))'\n".utf8),
                                       attributes: [.posixPermissions: 0o755])
        FileManager.default.createFile(atPath: slow, contents: Data("#!/bin/sh\nsleep 5\n".utf8), attributes: [.posixPermissions: 0o755])
        let live = AssetServiceClient { args, timeout in AssetServiceClient.run(executable: quick, arguments: args, timeout: timeout) }
        assertEqual(live.inventory(), inventory, "The live runner reads a real child's JSON (its stdin is /dev/null, so cat ends)")
        let started = Date()
        assertTrue(AssetServiceClient.run(executable: slow, arguments: [], timeout: 1) == nil && Date().timeIntervalSince(started) < 4,
                   "A child past its timeout is stopped and fails closed")
        assertTrue(AssetServiceClient.run(executable: bin + "/missing", arguments: [], timeout: 1) == nil, "A missing helper fails closed")
        print("✅ asset-service client passed!\n")
    }

    // MARK: Scan

    static func testIntelligenceScan() {
        print("Testing Apple Intelligence scan...")
        let all = AIFixture.allIDs
        let fx = AIFixture()
        fx.inventory = spatialRetiredInventory
        fx.bools["com.apple.assistant.support|Assistant Enabled"] = false
        var rows = MacTweaksIntelligence.scan(fx.environment, inventory: fx.inventory)
        func row(_ id: String) -> MacTweaksRow? { rows.first { $0.id == id } }
        assertTrue(row("spatial-photos") == nil, "Spatial Photos is hidden: the service no longer knows its set")
        assertTrue(row("siri")?.countLabel == "Off", "Siri is listed, showing off")
        assertEqual(row("siri")?.outcome, "Stays off, now locked off", "...and the plan says it stays off, now locked")
        assertEqual(row("writing-tools")?.outcome, "Turns off", "An on feature is turned off")
        assertTrue(rows.allSatisfy { !$0.readOnly && $0.isDefault }, "With no managing profile every feature is changeable and starts ticked")
        assertTrue(!rows.contains { MacTweaksIntelligence.isActionRow($0.id) }, "No action row while Apple Intelligence is on")
        assertEqual(fx.profileFileRemovals, 0, "Without the profile installed, its file is left alone")
        let summary = MacTweaksIntelligence.summary(rows: rows, context: .init(inventory: fx.inventory))
        assertTrue(summary.contains("aren't on this Mac") && summary.hasSuffix(MacTweaksIntelligence.everyAccount),
                   "The summary says the models aren't here, and that it changes every account")

        // The same code on macOS 27.2's report: Spatial Photos shown again, the models sized, and
        // a turn-off that deletes them.
        let downloadedRows = MacTweaksIntelligence.scan(fx.environment, inventory: downloadedInventory)
        let downloadedContext = MacTweaksIntelligence.ScanContext(inventory: downloadedInventory)
        assertEqual(downloadedRows.first { $0.id == "spatial-photos" }?.countLabel, "On", "With its set known again, Spatial Photos is shown, on")
        assertTrue(MacTweaksIntelligence.summary(rows: downloadedRows, context: downloadedContext).contains("8.0 GB of models on this Mac"),
                   "...the summary sizes the models")
        assertTrue(MacTweaksIntelligence.planNotes(ticked: downloadedRows, shown: downloadedRows, context: downloadedContext)
                    .contains("Deletes 8.0 GB of models and stops macOS downloading them again."),
                   "...and a turn-off says what it deletes")

        // M4 in the scan: another profile's key makes the row read-only and unticked.
        fx.forced["com.apple.applicationaccess|allowWritingTools"] = true
        fx.bools["com.apple.applicationaccess|allowWritingTools"] = true
        rows = MacTweaksIntelligence.scan(fx.environment, inventory: fx.inventory)
        assertTrue(row("writing-tools")?.readOnly == true && row("writing-tools")?.isDefault == false && row("writing-tools")?.countLabel == "Managed",
                   "A feature another profile forces on is Managed, read-only and unticked")
        fx.forced = [:]

        // Lightspot's profile turns it off: the turn-on row, unticked; the features read-only; no
        // finish row and no file left behind while the models are 0 bytes (B4, M2, m7).
        fx.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: ["spatial-photos"], features: all)
        rows = MacTweaksIntelligence.scan(fx.environment, inventory: fx.inventory)
        assertEqual(rows.first?.id, MacTweaksIntelligence.turnOnID, "A turn-on row comes first")
        assertTrue(rows.first?.isDefault == false && rows.first?.exclusive == true, "...unticked, and applied alone")
        assertTrue(!rows.contains { $0.id == MacTweaksIntelligence.finishRemovalID }, "No finish row while the sets to remove hold 0 bytes")
        assertTrue(rows.filter { !MacTweaksIntelligence.isActionRow($0.id) }.allSatisfy(\.readOnly), "...and the feature rows are read-only")
        assertEqual(fx.profileFileRemovals, 1, "A scan that finds the profile installed removes its file")
        // With models left in the sets it blocks, a finish row, ticked and applied alone.
        fx.inventory = aiInventory(retired: [Catalog.spatialModels], bytes: [Catalog.foundationModels: 4_000_000_000])
        rows = MacTweaksIntelligence.scan(fx.environment, inventory: fx.inventory)
        assertTrue(rows.first?.id == MacTweaksIntelligence.finishRemovalID && rows.first?.isDefault == true && rows.first?.exclusive == true,
                   "With models still on disk, a finish row comes first, ticked")
        assertEqual(MacTweaksTicks.defaults(rows), [MacTweaksIntelligence.finishRemovalID], "...and only it starts ticked")
        // An unknown size counts as something to remove; a model only a kept feature needs doesn't.
        fx.inventory = aiInventory(retired: [Catalog.spatialModels], unknownSizes: true)
        assertTrue(MacTweaksIntelligence.scan(fx.environment, inventory: fx.inventory).contains { $0.id == MacTweaksIntelligence.finishRemovalID },
                   "An unknown size offers the finish row")
        fx.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: ["xcode-completion", "spatial-photos"], features: all)
        fx.inventory = aiInventory(retired: [Catalog.spatialModels], bytes: [Catalog.codeModels: 2_000_000_000])
        assertTrue(!MacTweaksIntelligence.scan(fx.environment, inventory: fx.inventory).contains { $0.id == MacTweaksIntelligence.finishRemovalID },
                   "Models a kept feature needs offer no finish row")

        // M5: a stale profile can be reinstalled: changeable rows, ticked from its marker, the new
        // feature named.
        fx.inventory = spatialRetiredInventory
        fx.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: ["mail"], features: all.subtracting(["safari-summaries"]))
        rows = MacTweaksIntelligence.scan(fx.environment, inventory: fx.inventory)
        assertTrue(!rows.contains { $0.id == MacTweaksIntelligence.finishRemovalID }, "A stale profile offers no finish row")
        assertTrue(rows.first { $0.id == MacTweaksIntelligence.turnOnID }?.isDefault == false, "...its turn-on row starts unticked")
        assertTrue(rows.filter { !MacTweaksIntelligence.isActionRow($0.id) }.allSatisfy { !$0.readOnly }, "...and every feature is changeable")
        assertTrue(row("safari-summaries")?.isDefault == true && row("safari-summaries")?.caveat == MacTweaksIntelligence.staleCaveat,
                   "The new feature starts ticked, with a caveat")
        assertTrue(row("mail")?.isDefault == false && row("siri")?.isDefault == true, "...the marker's kept feature unticked, the others ticked")
        assertTrue(MacTweaksIntelligence.summary(rows: rows, context: .init(inventory: fx.inventory, installed: fx.installed)).contains("predates Safari summaries"),
                   "The summary names the new feature")

        // RemoveMacAI manages it: read-only with its caveat; Lightspot's own profile can still go.
        fx.installed = MacTweaksProfile.Installed()
        fx.removeMacAI = true
        rows = MacTweaksIntelligence.scan(fx.environment, inventory: fx.inventory)
        assertTrue(!rows.contains { MacTweaksIntelligence.isActionRow($0.id) }, "No action row under RemoveMacAI alone")
        assertTrue(rows.allSatisfy { $0.readOnly && $0.caveat == MacTweaksIntelligence.coexistCaveat }, "Every row is read-only and names RemoveMacAI")
        assertTrue(!MacTweaksTicks.hasTickable(rows), "...so nothing can be ticked, and the tick buttons go")
        assertTrue(MacTweaksIntelligence.summary(rows: rows, context: .init(inventory: fx.inventory, removeMacAI: true)).contains("RemoveMacAI"),
                   "The summary says RemoveMacAI manages it")
        fx.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: [], features: all)
        rows = MacTweaksIntelligence.scan(fx.environment, inventory: fx.inventory)
        assertTrue(rows.contains { $0.id == MacTweaksIntelligence.turnOnID } && MacTweaksTicks.hasTickable(rows),
                   "With Lightspot's profile installed too, its turn-on row is still offered")
        print("✅ Apple Intelligence scan passed!\n")
    }

    // MARK: Plan

    static func testIntelligencePlan() {
        print("Testing Apple Intelligence plan...")
        let all = AIFixture.allIDs
        let fx = AIFixture()
        fx.inventory = spatialRetiredInventory
        let shown = MacTweaksIntelligence.scan(fx.environment, inventory: fx.inventory)
        let ticked = shown.filter { !$0.readOnly && !MacTweaksIntelligence.isActionRow($0.id) }
        let context = MacTweaksIntelligence.ScanContext(inventory: fx.inventory)

        // B1: the plan is built from memory; it never reads the inventory.
        fx.inventoryCalls = 0
        let notes = MacTweaksIntelligence.planNotes(ticked: ticked, shown: shown, context: context)
        let engine = MacTweaksIntelligence.Engine(environment: fx.environment, shown: shown, scanned: context)
        _ = engine.planNotes(for: ticked)
        _ = engine.planNotes(for: ticked)
        assertEqual(fx.inventoryCalls, 0, "Building the plan, twice, never reads the inventory")

        // B4 and M6: 26.7.2's report, every set at 0 bytes. Exactly what apply does: no reset, the
        // download block.
        assertEqual(notes, ["Turns these features off for every account on this Mac.",
                            "Apple Intelligence's models aren't on this Mac. The profile stops macOS downloading them.",
                            "System Settings asks you to approve one profile."], "This Mac's plan says what apply does")
        assertTrue(!notes.joined().lowercased().contains("folder"), "...and mentions no folder files")
        // Kept features are named; models only kept features need aren't "not on this Mac".
        let keepXcode = ticked.filter { $0.id != "xcode-completion" }
        let codeOnly = MacTweaksIntelligence.ScanContext(inventory: aiInventory(retired: [Catalog.spatialModels], bytes: [Catalog.codeModels: 2_000_000_000]))
        let keptNotes = MacTweaksIntelligence.planNotes(ticked: keepXcode, shown: shown, context: codeOnly)
        assertTrue(keptNotes.contains("Kept on: Xcode predictive code completion."), "The plan names the kept features")
        assertTrue(keptNotes.contains { $0.hasPrefix("No models to remove: the ones on this Mac belong to features you kept.") },
                   "...and says the models on disk belong to them")
        // A size to delete, and an unknown one (m12: the plan counts what apply removes).
        let big = MacTweaksIntelligence.ScanContext(inventory: aiInventory(retired: [Catalog.spatialModels], bytes: [Catalog.foundationModels: 4_000_000_000]))
        assertTrue(MacTweaksIntelligence.planNotes(ticked: ticked, shown: shown, context: big).contains("Deletes 4.0 GB of models and stops macOS downloading them again."),
                   "The plan gives the size it deletes")
        let unknown = MacTweaksIntelligence.ScanContext(inventory: aiInventory(retired: [Catalog.spatialModels], unknownSizes: true))
        assertTrue(MacTweaksIntelligence.planNotes(ticked: ticked, shown: shown, context: unknown).contains { $0.hasPrefix("Asks macOS to remove the models") },
                   "An unknown size is a removal it asks for")
        // A set to remove that the service doesn't know stays, and the plan says so.
        let retiredCode = MacTweaksIntelligence.ScanContext(inventory: aiInventory(retired: [Catalog.spatialModels, Catalog.codeModels]))
        let retiredShown = MacTweaksIntelligence.scan(fx.environment, inventory: retiredCode.inventory)
        let retiredTicked = retiredShown.filter { !$0.readOnly && !MacTweaksIntelligence.isActionRow($0.id) } + [MacTweaksRow(id: "xcode-completion", symbol: "x", title: "x", detail: "")]
        assertTrue(MacTweaksIntelligence.planNotes(ticked: retiredTicked, shown: retiredShown, context: retiredCode)
                   .contains { $0.contains("Xcode code completion models stays: not found on this version of macOS") },
                   "A set the service doesn't know is named as staying")
        // The profile already installed, the turn-on and the finish plans.
        let installed = MacTweaksIntelligence.ScanContext(inventory: fx.inventory,
            installed: MacTweaksProfile.Installed(on: true, ai: true, kept: ["spatial-photos"], features: all))
        assertTrue(MacTweaksIntelligence.planNotes(ticked: ticked, shown: shown, context: installed).last == "The profile is already installed.",
                   "When the profile already matches, the plan says no approval is needed")
        let turnOn = MacTweaksRow(id: MacTweaksIntelligence.turnOnID, symbol: "x", title: "x", detail: "")
        assertTrue(MacTweaksIntelligence.planNotes(ticked: [turnOn], shown: shown, context: installed)
                   .contains("Lightspot asks for your administrator password to remove its profile."),
                   "Turning it back on says the administrator password removes the profile")
        let finish = MacTweaksRow(id: MacTweaksIntelligence.finishRemovalID, symbol: "x", title: "x", detail: "")
        let finishContext = MacTweaksIntelligence.ScanContext(inventory: big.inventory, installed: installed.installed)
        assertEqual(MacTweaksIntelligence.planNotes(ticked: [finish], shown: shown, context: finishContext),
                    ["Apple Intelligence stays off.", "Deletes 4.0 GB of models and stops macOS downloading them again."], "The finish plan")
        assertEqual(MacTweaksIntelligence.applyTitle(ticked: [finish]), MacTweaksIntelligence.finishRemovalTitle, "The finish row's button")
        // The button counts what apply turns off; features already off are only locked off.
        let alreadyOff = ticked.filter { $0.outcome == "Stays off, now locked off" }
        assertTrue(alreadyOff.count == 2 && ticked.count == 13, "The fixture ticks 13 features, 2 of them already off")
        assertEqual(MacTweaksIntelligence.applyTitle(ticked: ticked), "Turn off 11 features, lock 2 already off",
                    "The turn-off button counts the features it turns off, and the ones it only locks off")
        let turningOff = ticked.filter { $0.outcome != "Stays off, now locked off" }
        assertEqual(MacTweaksIntelligence.applyTitle(ticked: turningOff), "Turn off 11 features", "...only what it turns off when nothing else is ticked")
        assertEqual(MacTweaksIntelligence.applyTitle(ticked: alreadyOff), "Lock 2 features off", "...and only a lock for features already off")
        assertEqual(MacTweaksIntelligence.applyTitle(ticked: [turningOff[0], alreadyOff[0]]), "Turn off 1 feature, lock 1 already off", "...in the singular too")

        // m8: an action row is applied alone; ticking anything else unticks it.
        let rows = [finish.with(exclusive: true, isDefault: true), turnOn.with(exclusive: true, isDefault: false),
                    MacTweaksRow(id: "a", symbol: "x", title: "a", detail: ""), MacTweaksRow(id: "b", symbol: "x", title: "b", detail: "")]
        assertEqual(MacTweaksTicks.defaults(rows), [MacTweaksIntelligence.finishRemovalID], "Defaults tick the exclusive row alone")
        let both = MacTweaksTicks.toggled([MacTweaksIntelligence.finishRemovalID], MacTweaksIntelligence.turnOnID, in: rows)
        assertEqual(both, [MacTweaksIntelligence.turnOnID], "Ticking turn-on unticks the finish row")
        assertEqual(MacTweaksTicks.toggled(both, "a", in: rows), ["a"], "Ticking a feature unticks the action row")
        assertEqual(MacTweaksTicks.toggled(["a"], "b", in: rows), ["a", "b"], "Features tick together")
        assertEqual(MacTweaksTicks.toggled(["a", "b"], "a", in: rows), ["b"], "...and untick one by one")
        let locked = MacTweaksRow(id: "c", symbol: "x", title: "c", detail: "").with(readOnly: true)
        assertEqual(MacTweaksTicks.toggled(["b"], "c", in: rows + [locked]), ["b"], "A read-only row can't be ticked")
        print("✅ Apple Intelligence plan passed!\n")
    }

    // MARK: Apply

    static func testIntelligenceApply() {
        print("Testing Apple Intelligence apply flow...")
        let allIDs = AIFixture.allIDs
        let ticked = Catalog.availableFeatures.map { MacTweaksRow(id: $0.id, symbol: "x", title: $0.title, detail: "") }

        // A: the profile already matches, so the models go straight away; deleting shows the
        // Storage note.
        let a = AIFixture()
        a.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: [], features: allIDs)
        a.inventory = aiInventory(bytes: [Catalog.foundationModels: 100_000_000])
        let aResult = MacTweaksIntelligence.apply(ticked, env: a.environment)
        assertTrue(a.presented.isEmpty, "An already-matching profile isn't presented again")
        assertEqual(a.resetCalls, [Catalog.foundationModels, Catalog.visualModels, Catalog.spatialModels, Catalog.cleanUpModels, Catalog.codeModels]
                        .filter { Catalog.setsToRemove(keeping: []).contains($0) },
                    "Within a needed removal every known set to remove is asked about (the helper skips empty ones)")
        assertTrue(aResult.receipt.headline == "Apple Intelligence is off." && aResult.receipt.lines.contains { $0.hasPrefix("Deleted 100 MB") }
                   && aResult.receipt.notes.contains(MacTweaksIntelligence.storageNote) && aResult.receipt.isSuccess,
                   "The receipt reports the deletion and the Storage note, with the green check")

        // B, and the order of events: present, approved, then the resets (mutant a).
        let b = AIFixture()
        b.inventory = aiInventory(bytes: [Catalog.foundationModels: 50_000_000])
        b.resetQueues = Dictionary(uniqueKeysWithValues: Catalog.modelSets.filter { $0.name != Catalog.foundationModels }.map { ($0.name, [AssetResetOutcome.notPresent]) })
        b.onSleep = { count in if count == 2 { b.approve(b.presented[0]) } }
        let bRows = featureRows(b)
        let bResult = MacTweaksIntelligence.apply(bRows, shown: bRows, env: b.environment)
        let firstReset = b.events.firstIndex { $0.hasPrefix("reset:") }
        assertTrue(b.events.first == "present" && b.events.firstIndex(of: "approved").map { approved in firstReset.map { $0 > approved } ?? false } == true,
                   "The profile is presented, approved, and only then are models reset (\(b.events))")
        assertTrue(b.sleepLog.allSatisfy { $0 == 1 } && b.sleepCount == 2, "The approval wait polls every second")
        let removedAt = b.events.firstIndex(of: "file-removed")
        assertTrue(removedAt.map { at in (b.events.firstIndex(of: "approved") ?? .max) < at && at < (firstReset ?? .max) } == true,
                   "Once installed, the profile file is removed, before the models (\(b.events))")
        assertTrue(bResult.receipt.headline == "Apple Intelligence is off.", "It finishes once the profile is installed")
        assertEqual(b.waitStarts, 1, "The wait tells the provider it waits")

        // C: the wait is cancelled; nothing is reset, and the receipt says it waits.
        let c = AIFixture()
        c.inventory = aiInventory(bytes: [Catalog.foundationModels: 50_000_000])
        c.onSleep = { count in if count == 2 { c.cancelled = true } }
        let cResult = MacTweaksIntelligence.apply(featureRows(c), env: c.environment)
        assertTrue(c.resetCalls.isEmpty && cResult.receipt.headline == "Waiting for the profile." && !cResult.receipt.isSuccess,
                   "A cancelled approval removes no models, and its receipt is no success")
        // D: resume once installed, through the finish row.
        c.cancelled = false; c.onSleep = nil
        c.approve(.init(ai: [], tweaks: []))
        let finishRow = MacTweaksIntelligence.scan(c.environment, inventory: c.inventory).first { $0.id == MacTweaksIntelligence.finishRemovalID }
        assertTrue(finishRow?.isDefault == true, "With the profile installed and models left, a finish row is offered")
        let dResult = MacTweaksIntelligence.apply([finishRow!], env: c.environment)
        assertTrue(c.resetCalls.contains(Catalog.foundationModels) && dResult.receipt.headline == "Models removed.",
                   "Applying it finishes the removal")

        // B3: the finish row after the profile went away resets nothing.
        let f3 = AIFixture()
        f3.inventory = aiInventory(bytes: [Catalog.foundationModels: 4_000_000_000, Catalog.codeModels: 2_000_000_000])
        f3.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: ["xcode-completion"], features: allIDs)
        let staleFinish = MacTweaksIntelligence.scan(f3.environment, inventory: f3.inventory).first { $0.id == MacTweaksIntelligence.finishRemovalID }!
        f3.installed = MacTweaksProfile.Installed()
        let f3Result = MacTweaksIntelligence.apply([staleFinish], env: f3.environment)
        assertTrue(f3.resetCalls.isEmpty && f3Result.receipt.headline == "Nothing changed." && !f3Result.receipt.isSuccess,
                   "Finishing with the marker gone resets nothing")
        f3.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: [], features: allIDs.subtracting(["siri"]))
        _ = MacTweaksIntelligence.apply([staleFinish], env: f3.environment)
        assertTrue(f3.resetCalls.isEmpty, "...and so is finishing under a stale profile")
        // m11: every reset locked says so.
        f3.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: ["xcode-completion"], features: allIDs)
        f3.resetQueues = Dictionary(uniqueKeysWithValues: Catalog.modelSets.map { ($0.name, [AssetResetOutcome.locked, .locked, .locked]) })
        let lockedResult = MacTweaksIntelligence.apply([staleFinish], env: f3.environment)
        assertTrue(lockedResult.receipt.headline == "macOS is still using the models." && lockedResult.receipt.notes.first == MacTweaksIntelligence.lockedReason,
                   "Every reset locked: the headline and the restart note say so")

        // B4: 26.7.2's report, every set at 0 bytes. No reset, accurate copy, no finish row afterwards.
        let mac = AIFixture()
        mac.inventory = spatialRetiredInventory
        mac.onSleep = { count in if count == 1 { mac.approve(mac.presented[0]) } }
        let macRows = featureRows(mac)
        let macResult = MacTweaksIntelligence.apply(macRows, shown: macRows, env: mac.environment)
        assertTrue(mac.resetCalls.isEmpty, "With every set at 0 bytes, turning off sends no reset")
        assertEqual(macResult.receipt.notes, ["Apple Intelligence's models aren't on this Mac."], "...the receipt says the models aren't here, no Storage note")
        assertTrue(macResult.receipt.lines.isEmpty && macResult.receipt.problems.isEmpty && macResult.receipt.isSuccess, "...and claims nothing deleted")
        assertTrue(!(macResult.context.map { MacTweaksIntelligence.scan(mac.environment, context: $0) } ?? []).contains { $0.id == MacTweaksIntelligence.finishRemovalID },
                   "...and the next scan offers no finish row")
        // B2: the hidden Spatial Photos is kept, never forced off or blocked.
        let presentedMac = mac.presented[0]
        assertTrue(presentedMac.ai?.contains("spatial-photos") == true, "Hidden Spatial Photos is kept")
        let macDomains = profileDomains(presentedMac)
        assertTrue(macDomains["com.apple.spatialphotosrelive"] == nil
                   && macDomains[MacTweaksProfile.downloadDomain]?[MacTweaksProfile.downloadKey(Catalog.modelSet(Catalog.spatialModels)!)] == nil,
                   "...so the profile neither forces it off nor blocks its download")
        // B2: a feature kept at scan time stays kept when its set reads unknown at apply time.
        let kept = AIFixture()
        kept.inventory = spatialRetiredInventory
        let keptRows = featureRows(kept).filter { $0.id != "xcode-completion" }
        kept.inventory = aiInventory(retired: [Catalog.spatialModels, Catalog.codeModels])
        kept.onSleep = { count in if count == 1 { kept.approve(kept.presented[0]) } }
        _ = MacTweaksIntelligence.apply(keptRows, env: kept.environment)
        assertTrue(kept.presented[0].ai?.contains("xcode-completion") == true
                   && profileDomains(kept.presented[0])[MacTweaksProfile.downloadDomain]?[MacTweaksProfile.downloadKey(Catalog.modelSet(Catalog.codeModels)!)] == nil,
                   "A kept feature whose set reads unknown at apply stays kept, its download not blocked")

        // E: a locked set is asked again after 5 s and 15 s, then goes.
        let e = AIFixture()
        e.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: [], features: allIDs)
        e.inventory = aiInventory(bytes: [Catalog.foundationModels: 100])
        e.resetQueues[Catalog.foundationModels] = [.locked, .locked, .done]
        _ = MacTweaksIntelligence.apply(ticked, env: e.environment)
        assertEqual(e.resetCalls.filter { $0 == Catalog.foundationModels }.count, 3, "A locked set is retried until it goes")
        assertTrue(e.sleepLog.contains(5) && e.sleepLog.contains(15), "...waiting 5 s then 15 s")

        // F: the models clear only after macOS catches up; verification polls every 3 s.
        let f = AIFixture()
        f.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: [], features: allIDs)
        f.inventory = aiInventory(bytes: [Catalog.foundationModels: 200])
        f.autoZeroOnReset = false
        f.onSleep = { count in if count == 2 { f.zero(Catalog.foundationModels) } }
        let fResult = MacTweaksIntelligence.apply(ticked, env: f.environment)
        assertTrue(f.sleepLog == [3, 3], "Verification polls the inventory every 3 s")
        assertTrue(fResult.receipt.lines.contains { $0.contains("Deleted") }, "...and confirms the deletion once it clears")

        // m: a set that never clears stops after ten 3 s polls (30 s).
        let m = AIFixture()
        m.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: [], features: allIDs)
        m.inventory = aiInventory(bytes: [Catalog.foundationModels: 200])
        m.autoZeroOnReset = false
        let mResult = MacTweaksIntelligence.apply(ticked, env: m.environment)
        assertEqual(m.sleepLog, Array(repeating: 3, count: 10), "A set that never clears is polled ten times, every 3 s")
        assertTrue(mResult.receipt.headline.hasSuffix("Model removal is incomplete.") && !mResult.receipt.isSuccess,
                   "...and the receipt says the removal is incomplete")

        // g: a set the service doesn't know is never reset, even with bytes.
        let g = AIFixture()
        g.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: [], features: allIDs)
        g.inventory = AssetInventory(available: true, sets: aiInventory(bytes: [Catalog.foundationModels: 100]).sets.map {
            $0.name == Catalog.codeModels ? AssetSetInfo(name: $0.name, known: false, assetType: nil, bytes: 2_000_000_000) : $0
        })
        let gResult = MacTweaksIntelligence.apply(ticked, env: g.environment)
        assertTrue(!g.resetCalls.contains(Catalog.codeModels), "An unknown set with bytes is never reset")
        assertTrue(gResult.receipt.problems.contains { $0.contains("Xcode code completion models stays") }, "...and the receipt says it stays")

        // M3: a failed check after the reset never reads as deleted.
        let m3 = AIFixture()
        m3.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: [], features: allIDs)
        m3.inventory = aiInventory(bytes: [Catalog.foundationModels: 4_000_000_000])
        m3.autoZeroOnReset = false
        m3.afterReset = { _ in m3.inventory = aiInventory(unknownSizes: true) }
        let m3Result = MacTweaksIntelligence.apply(ticked, env: m3.environment)
        assertTrue(!m3Result.receipt.lines.contains { $0.contains("Deleted") }
                   && m3Result.receipt.problems.contains("Lightspot couldn't confirm the models were removed."),
                   "A failed check after the reset claims nothing deleted")
        // m6: the rescan's own availability reaches the provider.
        let m6 = AIFixture()
        m6.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: [], features: allIDs)
        m6.inventory = aiInventory(bytes: [Catalog.foundationModels: 4_000_000_000])
        m6.afterReset = { _ in m6.inventory = aiInventory(available: false) }
        let m6Result = MacTweaksIntelligence.apply(ticked, env: m6.environment)
        assertTrue(m6Result.context?.inventory?.available == false && MacTweaksIntelligence.modelBytes(m6Result.context?.inventory) == nil,
                   "After an apply the model total is unknown when the rescan couldn't say")

        // G: RemoveMacAI coexistence changes nothing.
        let gx = AIFixture()
        gx.removeMacAI = true
        gx.inventory = aiInventory(bytes: [Catalog.foundationModels: 100])
        let gxResult = MacTweaksIntelligence.apply(ticked, env: gx.environment)
        assertTrue(gx.presented.isEmpty && gx.resetCalls.isEmpty && gxResult.receipt.headline == "Nothing changed." && !gxResult.receipt.isSuccess,
                   "Under RemoveMacAI, Lightspot changes nothing")
        // m11: a profile that can't be written is no success.
        let w = AIFixture()
        w.inventory = spatialRetiredInventory
        w.presentError = CocoaError(.fileWriteNoPermission)
        let wResult = MacTweaksIntelligence.apply(featureRows(w), env: w.environment)
        assertTrue(wResult.receipt.headline == "Couldn't start." && !wResult.receipt.isSuccess, "A profile that can't be written is no success")

        // H: turn back on through the shared batch form, judged by the marker (m4).
        let turnOnRow = MacTweaksRow(id: MacTweaksIntelligence.turnOnID, symbol: "x", title: "on", detail: "")
        let h = AIFixture()
        h.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: [], features: allIDs)
        h.removeMacAI = true
        let hResult = MacTweaksIntelligence.apply([turnOnRow], env: h.environment)
        let script = h.adminScripts.first ?? ""
        assertTrue(script.hasPrefix("exec </dev/null; ( '/usr/bin/profiles' remove -identifier 'com.lightspot.app.tweaks' -forced ) 2>&1; printf")
                   && script.hasSuffix("exit 0"), "Turn-on removes the profile in the batch form, with a report per command")
        assertTrue(hResult.receipt.headline == "Apple Intelligence is back on." && hResult.receipt.isSuccess && h.deviceManagementOpened == 0,
                   "...back on once the marker is gone, RemoveMacAI's profile installed or not")
        // m3: a cancelled or refused prompt stops there.
        for answer in [QuickActionsProvider.PrivilegedRun.cancelled, .refused("no")] {
            let x = AIFixture()
            x.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: [], features: allIDs)
            x.adminAnswer = answer
            let xResult = MacTweaksIntelligence.apply([turnOnRow], env: x.environment)
            assertTrue(xResult.receipt.headline == "The profile is still installed." && x.deviceManagementOpened == 0 && x.waitStarts == 0 && x.sleepCount == 0,
                       "A \(answer) prompt stops there: no System Settings, no wait")
        }
        // The batch ran and the profile stayed: Device Management, a wait, the Remove instruction.
        let y = AIFixture()
        y.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: [], features: allIDs)
        y.adminRemovesProfile = false
        y.onSleep = { count in if count == 2 { y.installed = MacTweaksProfile.Installed() } }
        final class Lines: @unchecked Sendable { var all: [String] = [] }
        let lines = Lines()
        let yResult = MacTweaksIntelligence.apply([turnOnRow], env: y.environment) { lines.all.append($0) }
        assertTrue(y.deviceManagementOpened == 1 && lines.all.contains(MacTweaksIntelligence.removalInstruction) && yResult.receipt.headline == "Apple Intelligence is back on.",
                   "A profile that stays is removed in System Settings: select it, then click Remove")
        print("✅ Apple Intelligence apply flow passed!\n")
    }

    // MARK: Waits (the surviving mutants f and f2)

    static func testIntelligenceWaits() {
        print("Testing Apple Intelligence waits...")
        // f: a profile that never installs and is never cancelled ends after 600 one-second sleeps.
        let f = AIFixture()
        f.inventory = spatialRetiredInventory
        let fResult = MacTweaksIntelligence.apply(featureRows(f), env: f.environment)
        assertEqual(f.sleepCount, 600, "The approval wait stops after 600 sleeps (10 minutes)")
        // f2: every one of them is a second.
        assertTrue(f.sleepLog.allSatisfy { $0 == 1 }, "...each of 1 s")
        assertEqual(fResult.receipt.headline, "Waiting for the profile.", "...and ends waiting")
        assertTrue(f.resetCalls.isEmpty, "...with nothing reset")
        // The removal wait has the same cap.
        let r = AIFixture()
        r.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: [], features: AIFixture.allIDs)
        assertTrue(!MacTweaksIntelligence.waitForRemoval(env: r.environment) && r.sleepCount == 600 && r.sleepLog.allSatisfy { $0 == 1 },
                   "A removal wait stops after 600 one-second sleeps too")
        print("✅ Apple Intelligence waits passed!\n")
    }

    // MARK: Provider: the section's own wait, the search row, the overlay copy

    static func testIntelligenceProvider() {
        print("Testing Apple Intelligence in the provider...")
        // M1 and m1, against the real provider: the wait is the section's own, armed only while
        // it waits. A frozen clock and real sleeps keep the wait going until Esc.
        let fx = AIFixture()
        fx.inventory = spatialRetiredInventory
        var env = fx.environment
        env.intelligence.sleep = { _ in _ = usleep(2_000) }
        let provider = MacTweaksProvider(environment: env)
        func waitFor(_ what: String, _ done: (MacTweaksProvider.SectionState) -> Bool) -> MacTweaksProvider.SectionState {
            let deadline = Date().addingTimeInterval(20)
            while Date() < deadline {
                let state = provider.snapshot[.appleIntelligence]
                if done(state) { return state }
                usleep(5_000)
            }
            print("❌ FAIL: never got to \(what); at \(provider.snapshot[.appleIntelligence].phase)")
            exit(1)
        }
        provider.open(.appleIntelligence)
        let ready = waitFor("the scan") { $0.phase == .ready }
        assertTrue(provider.snapshot.appleIntelligenceScan?.inventory == spatialRetiredInventory, "The scan's context is kept for the plan")
        fx.inventoryCalls = 0
        let featureIDs = Set(ready.rows.filter { !$0.readOnly && !MacTweaksIntelligence.isActionRow($0.id) }.map(\.id))
        _ = provider.planNotes(.appleIntelligence, rows: ready.rows.filter { featureIDs.contains($0.id) })
        assertEqual(fx.inventoryCalls, 0, "The provider builds the plan without reading the inventory (B1)")
        provider.cancelWait(.appleIntelligence)
        provider.apply(.appleIntelligence, ids: featureIDs)
        let waiting = waitFor("the approval wait") { $0.waiting }
        assertEqual(MacTweaksProvider.escapeLabel(waiting), "Stop waiting", "While it waits, Esc stops waiting (M1)")
        assertEqual(MacTweaksProvider.escapeLabel(ready), "Close", "...and closes otherwise")
        provider.cancelWait(.freeUpSpace)
        usleep(150_000)
        assertTrue(provider.snapshot[.appleIntelligence].waiting, "An Esc for another section, or one before the wait, doesn't stop it")
        provider.cancelWait(.appleIntelligence)
        let done = waitFor("the receipt") { $0.phase == .finished }
        assertTrue(done.receipt?.headline == "Waiting for the profile." && !done.waiting && fx.resetCalls.isEmpty,
                   "Esc on the section stops its wait: the receipt says it waits, nothing was reset")

        // The copy the overlay shows for the wait and the close button (M1, m2).
        assertTrue(MacTweaksProvider.waitNote.contains("Esc stops waiting") && MacTweaksProvider.waitNote.contains("every second for 10 minutes"),
                   "The wait says what Esc does and how long Lightspot checks")
        assertTrue(MacTweaksProvider.closeHelp.contains("keeps going") && !MacTweaksProvider.closeHelp.contains("(Esc)"),
                   "The close button says the wait goes on, and isn't Esc")
        // m5: one Device Management link.
        assertEqual(SettingsProvider.shared.items.first { $0.name == "Device Management" }?.deepLink, SettingsProvider.deviceManagementLink,
                    "Settings' Device Management row uses the shared link")
        assertEqual(MacTweaksIntelligence.deviceManagementURL.absoluteString, SettingsProvider.deviceManagementLink, "...and so does the approval")
        // RemoveMacAI's order: the file, a second, then the pane.
        let home = NSTemporaryDirectory() + "lightspot-ai-present-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: home) }
        final class Steps: @unchecked Sendable { var all: [String] = [] }
        let steps = Steps()
        do {
            try MacTweaksIntelligence.presentProfile(.init(ai: [], tweaks: []), home: home,
                open: { steps.all.append("open " + ($0.isFileURL ? $0.lastPathComponent : $0.absoluteString)) },
                pause: { steps.all.append("pause \($0)") })
        } catch { assertTrue(false, "the profile is written: \(error)") }
        assertEqual(steps.all, ["open LightspotMacTweaks.mobileconfig", "pause 1.0", "open " + SettingsProvider.deviceManagementLink],
                    "The profile file opens, then a second later Device Management")
        let written = FileManager.default.contents(atPath: MacTweaksProfile.fileURL(home: home).path)
        assertTrue(written.flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } != nil,
                   "...the file in Application Support is a valid profile")

        // The search phrases open the section; System Settings keeps "apple intelligence".
        if MacTweaksSection.built.contains(.appleIntelligence) {
            for phrase in ["turn off apple intelligence", "remove apple intelligence", "delete apple intelligence models"] {
                let top = SearchEngine.shared.searchImmediate(SearchQuery(phrase))[.topHit]?.first
                assertEqual(top?.id, "top-" + MacTweaksProvider.intelligenceResultID, "'\(phrase)' opens Mac Tweaks' Apple Intelligence")
                if case .runQuickAction(let script, _) = top?.action {
                    assertEqual(MacTweaksProvider.section(forScript: script), .appleIntelligence, "...on its section")
                }
            }
            let bare = SearchEngine.shared.searchImmediate(SearchQuery("apple intelligence"))
            assertTrue(bare[.topHit]?.first?.promotedFrom == .systemSettings, "'apple intelligence' leaves System Settings' own row first")
            assertTrue((bare[.quickActions] ?? []).contains { $0.id == MacTweaksProvider.intelligenceResultID }, "...with Mac Tweaks' row below it")
        }
        assertTrue(MacTweaksProvider.isOpenScript(MacTweaksProvider.openScript) && MacTweaksProvider.section(forScript: MacTweaksProvider.openScript) == nil,
                   "The Mac Tweaks row opens the overlay as it was left")
        print("✅ Apple Intelligence in the provider passed!\n")
    }
}

extension MacTweaksRow {
    /// A copy with the flags the tests set.
    func with(exclusive: Bool? = nil, isDefault: Bool? = nil, readOnly: Bool? = nil) -> MacTweaksRow {
        var row = self
        if let exclusive { row.exclusive = exclusive }
        if let isDefault { row.isDefault = isDefault }
        if let readOnly { row.readOnly = readOnly }
        return row
    }
}

// MARK: - Settings (Mac Tweaks phase 3)

/// A fake Mac for the Settings section: preferences in memory (the user's own values and the
/// forced ones), launchd's disabled and loaded jobs, a temp home (the journal, the Dock backup and
/// a real `Library` folder whose hidden flag the live chflags call sets), a temp system root with a
/// fake Music.app and rcd plist, recorded restarts, and the profile's marker, approval and
/// administrator batch. Nothing here touches the real system.
final class SettingsFixture: @unchecked Sendable {
    let base: String
    let home: String
    let root: String
    var user: [String: PreferenceValue] = [:]
    var forcedValues: [String: PreferenceValue] = [:]
    var failingWrites: Set<String> = []
    /// "domain|key" → what a write there stores instead: it changed the user's value, not to
    /// what was asked.
    var writeReplacements: [String: PreferenceValue] = [:]
    var writes: [String] = []
    var profileFileRemovals = 0
    var disabled: Set<String> = []
    var loaded: Set<String> = []
    /// "verb label" → the status launchctl returns, e.g. "bootout com.apple.rcd" → 150.
    var failing: [String: Int32] = [:]
    var launchctlCalls: [[String]] = []
    var killed: [String] = []
    var events: [String] = []
    var installed = MacTweaksProfile.Installed()
    /// The keys the installed profile forces, as macOS applies them.
    var profileForced: Set<String> = []
    var presented: [MacTweaksProfile.Contents] = []
    var approveOnPresent = true
    var adminScripts: [String] = []
    var adminAnswer = QuickActionsProvider.PrivilegedRun.ran(status: 0, output: "")
    var adminRemovesProfile = true
    var deviceManagementOpened = 0
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    var sleepCount = 0
    var cancelled = false
    var os = (27, 2)
    /// Replaces the journal's file system (a failing write, a forbidden move).
    var fileSystem = MacTweaksJournal.FileSystem.live
    var inode: (@Sendable (String) -> UInt64?)?
    var background: (@Sendable ([(key: String, json: Data)]) -> MacTweaksSettings.BackgroundUndo)?

    init(_ name: String = "settings") {
        base = NSTemporaryDirectory() + "lightspot-settings-\(name)-\(getpid())-\(UUID().uuidString.prefix(6))"
        home = base + "/home"
        root = base + "/root"
        let fm = FileManager.default
        try? fm.createDirectory(atPath: home + "/Library/Application Support/Lightspot", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: root + "/System/Applications/Music.app/Contents/MacOS", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: root + "/System/Library/LaunchAgents", withIntermediateDirectories: true)
        fm.createFile(atPath: root + "/System/Applications/Music.app/Contents/MacOS/Music", contents: Data("music".utf8))
        fm.createFile(atPath: root + "/System/Library/LaunchAgents/com.apple.rcd.plist", contents: Data("<plist/>".utf8))
        // ~/Library starts hidden, as macOS ships it.
        _ = MacTweaksSettings.Environment.live.setHidden(home + "/Library", true)
    }

    deinit { try? FileManager.default.removeItem(atPath: base) }

    static func slot(_ domain: String, _ key: String) -> String { domain + "|" + key }
    func set(_ domain: String, _ key: String, _ value: PreferenceValue?) { user[Self.slot(domain, key)] = value }
    func value(_ domain: String, _ key: String) -> PreferenceValue? { user[Self.slot(domain, key)] }
    func force(_ domain: String, _ key: String, _ value: PreferenceValue) { forcedValues[Self.slot(domain, key)] = value }

    /// macOS installs a profile: its marker, and every key it forces.
    func installProfile(_ contents: MacTweaksProfile.Contents) {
        removeProfile()
        for tweak in MacTweaksSettings.profileTweaks(contents.tweaks) {
            for change in tweak.changes {
                switch change {
                case .restriction(let key):
                    forcedValues[Self.slot("com.apple.applicationaccess", key)] = .bool(false)
                    profileForced.insert(Self.slot("com.apple.applicationaccess", key))
                case .forced(let domain, let key, let value):
                    forcedValues[Self.slot(domain, key)] = value
                    profileForced.insert(Self.slot(domain, key))
                default: break
                }
            }
        }
        installed = MacTweaksProfile.Installed(on: true, ai: contents.ai != nil, kept: contents.ai ?? [],
                                               tweaks: MacTweaksSettings.profileTweakIDs(contents.tweaks),
                                               features: Set(Catalog.availableFeatures(os: os).map(\.id)))
    }

    func removeProfile() {
        for slot in profileForced { forcedValues[slot] = nil }
        profileForced = []
        installed = MacTweaksProfile.Installed()
    }

    /// Dock tiles for these apps, in order.
    static func tile(_ id: String?, _ label: String) -> [String: Any] {
        var data: [String: Any] = ["file-label": label, "file-data": ["_CFURLString": "file:///Applications/\(label).app/"]]
        if let id { data["bundle-identifier"] = id }
        return ["GUID": Int.random(in: 1...1_000_000), "tile-type": id == nil ? "spacer-tile" : "file-tile", "tile-data": data]
    }

    func setDock(_ apps: [(String?, String)]) {
        user[Self.slot("com.apple.dock", "persistent-apps")] = PreferenceValue(apps.map { Self.tile($0.0, $0.1) } as NSArray)
    }

    var dockIDs: [String?] { MacTweaksDock.tiles(value("com.apple.dock", "persistent-apps")).map(MacTweaksDock.bundleID) }

    var store: PreferenceStore {
        var store = PreferenceStore()
        store.read = { [self] domain, key in forcedValues[Self.slot(domain, key)] ?? user[Self.slot(domain, key)] }
        store.userValue = { [self] domain, key in user[Self.slot(domain, key)] }
        store.isForced = { [self] domain, key in forcedValues[Self.slot(domain, key)] != nil }
        store.write = { [self] domain, key, value in
            let slot = Self.slot(domain, key)
            guard !failingWrites.contains(slot) else { return false }
            user[slot] = writeReplacements[slot] ?? value
            writes.append(slot)
            events.append("write:" + slot)
            return true
        }
        return store
    }

    var musicLabel: String? {
        let app = root + "/System/Applications/Music.app"
        func ino(_ path: String) -> UInt64? { var info = stat(); return lstat(path, &info) == 0 ? UInt64(info.st_ino) : nil }
        guard let a = ino(app), let e = ino(app + "/Contents/MacOS/Music") else { return nil }
        return "application.com.apple.Music.\(a).\(e)"
    }

    var environment: MacTweaksProvider.Environment {
        var env = MacTweaksProvider.Environment(home: home)
        env.systemRoot = root
        env.userID = 501
        env.now = { [self] in clock }
        env.runAdmin = { [self] script in
            adminScripts.append(script)
            events.append("admin")
            if case .ran = adminAnswer, adminRemovesProfile, script.contains("'/usr/bin/profiles' remove") { removeProfile() }
            return adminAnswer
        }
        var ai = MacTweaksIntelligence.Environment.inert
        ai.profileInstalled = { [self] in installed }
        ai.presentProfile = { [self] contents in
            presented.append(contents)
            events.append("present")
            if approveOnPresent { installProfile(contents) }
        }
        ai.openDeviceManagement = { [self] in deviceManagementOpened += 1 }
        ai.removeProfileFile = { [self] in profileFileRemovals += 1 }
        ai.sleep = { [self] seconds in
            clock = clock.addingTimeInterval(seconds)
            sleepCount += 1
            if sleepCount > 2_000 { cancelled = true }
        }
        ai.isCancelled = { [self] in cancelled }
        ai.osVersion = { [self] in os }
        env.intelligence = ai
        var settings = MacTweaksSettings.Environment.live
        settings.preferences = store
        settings.launchctl = { [self] args in
            launchctlCalls.append(args)
            let label = args.count > 1 ? String(args[1].split(separator: "/").last ?? "") : ""
            switch args.first {
            case "print-disabled":
                return (0, "\tdisabled services = {\n" + disabled.sorted().map { "\t\t\"\($0)\" => disabled" }.joined(separator: "\n") + "\n\t}\n")
            case "print":
                return (loaded.contains(label) ? 0 : 113, "")
            case "disable":
                if let status = failing["disable \(label)"] { return (status, "Could not disable: \(status)") }
                disabled.insert(label)
            case "enable":
                if let status = failing["enable \(label)"] { return (status, "Could not enable: \(status)") }
                disabled.remove(label)
            case "bootout":
                if let status = failing["bootout \(label)"] { return (status, "Boot-out failed: \(status): Operation not permitted") }
                loaded.remove(label)
            case "bootstrap":
                let plistLabel = ((args.last ?? "") as NSString).lastPathComponent.replacingOccurrences(of: ".plist", with: "")
                if let status = failing["bootstrap \(plistLabel)"] { return (status, "Bootstrap failed: \(status)") }
                loaded.insert(plistLabel)
            default:
                return (1, "unexpected launchctl call")
            }
            return (0, "")
        }
        if let inode { settings.inode = inode }
        settings.restart = { [self] name in killed.append(name); events.append("killall " + name); return true }
        // No Dock process to look at: nothing waits for one (`FakeDock` drives that), and a pause
        // moves the fake clock.
        settings.runningDock = nil
        settings.pause = { [self] seconds in clock = clock.addingTimeInterval(seconds) }
        settings.fileSystem = fileSystem
        settings.osVersion = { [self] in os }
        settings.background = background
        env.settings = settings
        return env
    }

    var journalURL: URL { MacTweaksJournal.url(home: home) }
    var journal: MacTweaksJournal { MacTweaksJournal.load(url: journalURL).journal ?? MacTweaksJournal() }
    var reading: MacTweaksSettings.Reading { MacTweaksSettings.read(environment) }
    var rows: [MacTweaksRow] { MacTweaksSettings.rows(reading) }
    func row(_ id: String) -> MacTweaksRow? { rows.first { $0.id == id } }
    func state(_ id: String) -> MacTweaksSettings.State? { MacTweaksSettings.tweak(id).map { MacTweaksSettings.state($0, reading) } }

    /// Applies the rows with these IDs, as the scan shows them.
    @discardableResult
    func apply(_ ids: [String]) -> MacTweaksSettings.ApplyResult {
        let shown = rows
        return MacTweaksSettings.apply(shown.filter { ids.contains($0.id) }, env: environment)
    }
}


/// A Dock for the restart checks, on the fixture's clock: launchd starts a new one 0.3 s after
/// each kill, and a Dock killed within `writesWhenKilled` of its start (or one of the next
/// `clobberNext` kills) writes the icons it started with over the change, as 1.4.0's QA saw.
final class FakeDock: @unchecked Sendable {
    let fx: SettingsFixture
    var pid: Int32 = 400
    var started: Date
    var loaded: PreferenceValue?
    var writesWhenKilled: ClosedRange<TimeInterval>?
    var clobberNext = 0
    var comesBack = true
    var alive = true
    var kills = 0
    var clobbers = 0
    var agesAtKill: [TimeInterval] = []
    var backupURL: URL?
    var backupAtKill: [Bool] = []
    private let slot = SettingsFixture.slot("com.apple.dock", "persistent-apps")

    init(_ fx: SettingsFixture) {
        self.fx = fx
        started = fx.clock
        loaded = fx.user[slot]
    }

    var running: MacTweaksDock.Running? { alive && fx.clock >= started ? MacTweaksDock.Running(pid: pid, started: started) : nil }

    func pause(_ seconds: TimeInterval) { fx.clock = fx.clock.addingTimeInterval(seconds) }

    func kill() {
        kills += 1
        if let backupURL { backupAtKill.append(FileManager.default.fileExists(atPath: backupURL.path)) }
        if alive {
            let age = fx.clock.timeIntervalSince(started)
            agesAtKill.append(age)
            if clobberNext > 0 || writesWhenKilled?.contains(age) == true {
                clobberNext = max(clobberNext - 1, 0)
                clobbers += 1
                fx.user[slot] = loaded
            }
        }
        alive = comesBack
        guard comesBack else { return }
        pid += 1
        started = fx.clock.addingTimeInterval(0.3)
        loaded = fx.user[slot]
    }
}

extension TestRunner {
    static func runSettingsTests() {
        testSettingsCatalog()
        testSettingsValues()
        testSettingsJournal()
        testSettingsWriteFailures()
        testSettingsState()
        testSettingsPlan()
        testSettingsScratchDomains()
        testSettingsMusicAndKeys()
        testSettingsDockAndLibrary()
        testDockRestartChecked()
        testSettingsProfile()
        testSettingsUndoEverything()
        testSettingsTicksAndProvider()
    }

    // MARK: Catalog

    static func testSettingsCatalog() {
        print("Testing Settings catalog...")
        let catalog = MacTweaksSettings.catalog
        assertEqual(catalog.count, 41, "RemoveMacAI's 41 tweaks")
        assertEqual(Set(catalog.map(\.id)).count, catalog.count, "Tweak IDs are unique")
        let keys = catalog.flatMap { $0.changes.map(\.key) }
        assertEqual(Set(keys).count, keys.count, "No two tweaks change the same setting")
        assertTrue(catalog.allSatisfy { !$0.changes.isEmpty && ($0.changes.allSatisfy(\.inProfile) || !$0.inProfile) },
                   "A tweak is all profile or all local")
        assertEqual(MacTweaksSettings.Group.allCases.map(\.title), ["Privacy", "Annoyances", "Apple apps", "Finder", "Dock and windows", "Typing"],
                    "RemoveMacAI's groups, in order")
        assertEqual(catalog.map(\.group), catalog.map(\.group).sorted { MacTweaksSettings.Group.allCases.firstIndex(of: $0)! < MacTweaksSettings.Group.allCases.firstIndex(of: $1)! },
                    "The catalog runs group by group")
        let recommended = Set(MacTweaksSettings.tweaks(in: .recommended).map(\.id))
        let maximum = Set(MacTweaksSettings.tweaks(in: .maximumPrivacy).map(\.id))
        assertEqual(recommended, ["analytics", "personalized-ads", "improve-siri", "improve-search", "spotlight-web", "lookup-suggestions",
                                  "click-to-desktop", "file-extensions", "path-bar", "folders-first", "ds-store", "dock-recents"],
                    "Recommended is RemoveMacAI's")
        assertEqual(maximum, recommended.union(["safari-suggestions", "game-center"]), "Maximum privacy adds Game Center and Safari's suggestions")
        assertTrue(Set(catalog.map(\.id)).isDisjoint(with: Set(Catalog.features.map(\.id))), "Tweak IDs don't clash with Apple Intelligence's")
        // The profile records these IDs: renaming one would orphan an installed profile.
        assertEqual(catalog.filter(\.inProfile).map(\.id), ["analytics", "personalized-ads", "improve-siri", "improve-search", "spotlight-web",
                                                             "lookup-suggestions", "safari-suggestions", "game-center", "iphone-mirroring",
                                                             "music-classic", "book-store"], "The profile tweak IDs are fixed")
        let mdmOnly: Set<String> = ["allowedExternalIntelligenceWorkspaceIDs", "allowRosettaUsageAwareness", "allowSafariHistoryClearing",
                                    "allowSafariPrivateBrowsing", "forceBypassScreenCaptureAlert"]
        let restrictionKeys = catalog.flatMap(\.changes).compactMap { change -> String? in
            if case .restriction(let key) = change { return key }
            return nil
        }
        assertTrue(mdmOnly.isDisjoint(with: restrictionKeys), "No restriction needs an MDM server")
        assertTrue(Set(catalog.flatMap(\.restart)).isSubset(of: ["Finder", "Dock", "SystemUIServer"]), "Only Finder, the Dock and SystemUIServer restart")
        let dsStore = MacTweaksSettings.tweak("ds-store")
        assertEqual(dsStore?.changes.count, 2, "The .DS_Store tweak covers network and USB drives")
        assertEqual(dsStore?.restart, ["Finder"], "...and restarts Finder, as the quick action does")
        assertEqual(MacTweaksSettings.tweak("music-classic")?.changes, [.restriction("allowMusicService")], "Apple Music: the restriction")
        assertEqual(MacTweaksSettings.tweak("music-launches")?.changes, [.musicLaunches], "Music's launch entry")
        assertEqual(MacTweaksSettings.tweak("media-keys")?.changes, [.service("com.apple.rcd")], "The media keys: com.apple.rcd")
        assertTrue(MacTweaksSettings.tweak("media-keys")?.presets.isEmpty == true && MacTweaksSettings.tweak("music-launches")?.presets.isEmpty == true,
                   "Neither Music level that stops things is in a preset")
        // Decision 4: macOS 13 for the long-standing keys, RemoveMacAI's floors for the rest.
        let thirteen: Set<String> = ["file-extensions", "hidden-files", "path-bar", "status-bar", "folders-first", "search-this-folder",
                                     "extension-warning", "path-in-title", "trash-30-days", "ds-store", "save-locally", "expanded-save",
                                     "dock-recents", "dock-delay", "dock-bounce", "minimize-to-app", "window-animations", "screenshot-shadow",
                                     "autocorrect", "smart-punctuation", "double-space-period", "auto-capitalize", "key-repeat"]
        for tweak in catalog {
            let expected: (Int, Int) = thirteen.contains(tweak.id) ? (13, 0)
                : (["iphone-mirroring", "book-store", "tile-margins"].contains(tweak.id) ? (15, 0) : (14, 0))
            assertTrue(tweak.since == expected, "\(tweak.id) is since \(expected)")
        }
        let symbols = catalog.map(\.symbol) + MacTweaksSettings.Preset.allCases.map(\.symbol)
        assertTrue(symbols.allSatisfy { !$0.isEmpty }, "Every row has a symbol")
        print("✅ Settings catalog passed!\n")
    }

    // MARK: Values

    static func testSettingsValues() {
        print("Testing preference values...")
        assertEqual(PreferenceValue(NSNumber(value: true)), .bool(true), "A CFBoolean is a bool")
        assertEqual(PreferenceValue(NSNumber(value: 3)), .int(3), "An integer stays one")
        assertEqual(PreferenceValue(NSNumber(value: 0.5)), .double(0.5), "A 64-bit real is a double")
        if case .plist = PreferenceValue(NSNumber(value: Float(0.15))) {} else { assertTrue(false, "A 32-bit real is kept as a property list") }
        assertEqual(PreferenceValue(NSNumber(value: Float(0.15)))?.realValue.map { Float($0) }, Float(0.15), "...and reads back as itself")
        assertEqual(PreferenceValue("SCcf" as NSString), .string("SCcf"), "A string")
        if case .plist = PreferenceValue([1, 2] as NSArray) {} else { assertTrue(false, "An array is a property list") }
        assertTrue(PreferenceValue(nil) == nil, "Unset is nil")
        // Matching: booleans and 0/1, the strings macOS reads as booleans, never int 2 for true.
        let t = PreferenceValue.bool(true), f = PreferenceValue.bool(false)
        assertTrue(t.matches(.int(1)) && f.matches(.int(0)) && !t.matches(.int(0)), "Booleans match 0/1")
        assertTrue(t.matches(.string("YES")) && t.matches(.string("true")) && f.matches(.string("no")) && !t.matches(.string("y")),
                   "...and the strings CFPreferencesGetAppBooleanValue accepts")
        assertTrue(!PreferenceValue.int(2).matches(.bool(true)) && PreferenceValue.int(1).matches(.bool(true)) && PreferenceValue.int(2).matches(.int(2)),
                   "An int 2 never matches true")
        assertTrue(PreferenceValue.double(0).matches(.int(0)) && PreferenceValue.double(0).matches(PreferenceValue(NSNumber(value: Float(0)))),
                   "Reals match the same number, 32-bit too")
        assertTrue(!PreferenceValue.string("SCcf").matches(nil) && !t.matches(nil), "Unset matches nothing")
        // What the plan shows.
        assertEqual(PreferenceValue.double(0).defaultsArguments, "-float 0.0", "Doubles as defaults takes them")
        assertEqual(PreferenceValue.string("SC cf").defaultsArguments, "-string 'SC cf'", "Strings quoted when they need it")
        let dockDelay = MacTweaksSettings.commands(MacTweaksSettings.tweak("dock-delay")!, undoing: false, MacTweaksSettings.Reading())
        assertEqual(dockDelay, ["defaults write com.apple.dock autohide-delay -float 0.0"], "Commands read as defaults takes them")
        let siri = MacTweaksSettings.commands(MacTweaksSettings.tweak("improve-siri")!, undoing: false, MacTweaksSettings.Reading())
        assertEqual(siri, ["profile: com.apple.assistant.support 'Siri Data Sharing Opt-In Status' = 2 (locked)"], "...and profile keys as profile lines")
        // Codable round trip, every case.
        for value in [PreferenceValue.bool(false), .int(-4), .double(0.25), .string("x"), PreferenceValue(NSNumber(value: Float(0.15)))!] {
            let data = try? JSONEncoder().encode(value)
            assertEqual(data.flatMap { try? JSONDecoder().decode(PreferenceValue.self, from: $0) }, value, "\(value) round-trips through the journal")
        }
        print("✅ Preference values passed!\n")
    }

    // MARK: Journal

    static func testSettingsJournal() {
        print("Testing the undo journal...")
        let fx = SettingsFixture("journal")
        let url = fx.journalURL
        var journal = MacTweaksJournal()
        let first = MacTweaksJournal.Entry.pref(tweak: "hidden-files", date: fx.clock, domain: "com.apple.finder", key: "AppleShowAllFiles",
                                                previous: .int(0), restart: ["Finder"])
        assertTrue(journal.recordIfAbsent("pref:com.apple.finder:AppleShowAllFiles", first), "The first previous value is recorded")
        let later = MacTweaksJournal.Entry.pref(tweak: "hidden-files", date: fx.clock, domain: "com.apple.finder", key: "AppleShowAllFiles",
                                                previous: .bool(true), restart: ["Finder"])
        assertTrue(!journal.recordIfAbsent("pref:com.apple.finder:AppleShowAllFiles", later), "...and a later one never replaces it")
        assertEqual(journal.entry("pref:com.apple.finder:AppleShowAllFiles")?.previous, .int(0), "...so undo puts back the first")
        // Background Items' entries are its own JSON, kept byte for byte; an unknown kind too.
        let background = #"{"date":"2026-10-30T14:05:00Z","domain":"system","kind":"background","label":"us.zoom.ZoomDaemon","owner":"ZoomDaemon","plist":"/Library/LaunchDaemons/us.zoom.ZoomDaemon.plist","tweak":"background:system/us.zoom.ZoomDaemon","wasDisabled":false,"wasLoaded":false}"#
        assertTrue(journal.recordIfAbsent("background:system/us.zoom.ZoomDaemon", Data(background.utf8)), "A raw entry is recorded")
        assertTrue(!journal.recordIfAbsent("not-an-object", Data("[1]".utf8)), "...only a JSON object")
        let future = #"{"kind":"firmware","tweak":"future","value":{"nested":[1,2,3]}}"#
        assertTrue(journal.recordIfAbsent("firmware:x", Data(future.utf8)), "A kind this version doesn't know is kept")
        do { try journal.saveAhead(url: url) } catch { assertTrue(false, "the journal saves: \(error)") }
        let bytes = FileManager.default.contents(atPath: url.path) ?? Data()
        let loaded = MacTweaksJournal.load(url: url).journal
        assertEqual(loaded?.json("background:system/us.zoom.ZoomDaemon"), Data(background.utf8), "Background Items' JSON comes back byte for byte")
        assertEqual(loaded?.entries(kind: "background").map(\.key), ["background:system/us.zoom.ZoomDaemon"], "...listed by its kind")
        assertEqual(loaded?.json("firmware:x"), Data(future.utf8), "...and so does an unknown kind")
        assertEqual(loaded?.entry("pref:com.apple.finder:AppleShowAllFiles"), first, "A typed entry decodes")
        try? loaded?.saveAhead(url: url)
        assertEqual(FileManager.default.contents(atPath: url.path), bytes, "Load then save leaves the file byte for byte")
        let text = String(decoding: bytes, as: UTF8.self)
        assertTrue(text.contains("\"version\" : 1") && text.contains("\"previous\":{\"int\":0}"), "The file is versioned, the previous value typed")

        // Unreadable: a scan reports it and moves nothing; a write moves it aside, each under its own name.
        for _ in 0..<2 {
            try? Data("garbage".utf8).write(to: url)
            if case .unreadable = MacTweaksJournal.status(url: url, home: fx.home) {} else { assertTrue(false, "A garbled journal reads as unreadable") }
            assertEqual(FileManager.default.contents(atPath: url.path), Data("garbage".utf8), "...and a scan leaves it where it is")
            let access = MacTweaksJournal.loadForWriting(url: url, now: fx.clock, home: fx.home)
            assertTrue(access.journal?.isEmpty == true && access.movedAside != nil, "A write moves it aside and starts empty")
        }
        let folder = url.deletingLastPathComponent().path
        let kept = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasPrefix("tweaks-journal-unreadable-") }
        assertEqual(kept.count, 2, "Two unreadable journals are both kept, each under its own name")
        // One that can't be moved: never overwritten, every change refused, the section read-only.
        // In a 0555 folder a scan says it is blocked.
        if getuid() != 0 {
            try? Data("garbage".utf8).write(to: url)
            try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
            let status = MacTweaksJournal.status(url: url, home: fx.home)
            // Writable again before the check, so a failing run leaves a folder it can remove.
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
            if case .blocked = status {} else { assertTrue(false, "An unmovable journal blocks") }
        }
        // The apply, with a move that fails in a folder that still takes writes: only the block can
        // stop it there (a 0555 folder would refuse the journal's own save as well).
        try? Data("garbage".utf8).write(to: url)
        var unmovable = MacTweaksJournal.FileSystem.live
        unmovable.move = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        unmovable.canRename = { _ in false }
        fx.fileSystem = unmovable
        let blocked = fx.apply(["file-extensions"])
        assertTrue(blocked.receipt.headline == "Nothing changed." && !blocked.receipt.isSuccess && fx.value("NSGlobalDomain", "AppleShowAllExtensions") == nil
                   && blocked.receipt.problems.first?.contains("can't read or move its undo journal") == true,
                   "...an apply changes nothing, and says the journal stops it: \(blocked.receipt.problems)")
        assertTrue(fx.writes.isEmpty, "...not one preference written")
        assertTrue(blocked.rescanned.allSatisfy(\.readOnly), "...every row is read-only")
        assertEqual(FileManager.default.contents(atPath: url.path), Data("garbage".utf8), "...and the file is never overwritten")
        fx.fileSystem = .live
        try? FileManager.default.removeItem(at: url)
        // Write-ahead: a journal that can't be saved stops the change.
        let failing = SettingsFixture("journal-fail")
        var fs = MacTweaksJournal.FileSystem.live
        fs.write = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        failing.fileSystem = fs
        let result = failing.apply(["file-extensions"])
        assertTrue(failing.value("NSGlobalDomain", "AppleShowAllExtensions") == nil && failing.writes.isEmpty,
                   "A journal that can't be saved first means nothing is written")
        assertTrue(result.receipt.problems.contains { $0.contains("couldn't save its undo journal") }, "...and the receipt says why")
        // An empty journal leaves no file.
        try? MacTweaksJournal().saveAhead(url: failing.journalURL)
        assertTrue(!FileManager.default.fileExists(atPath: failing.journalURL.path), "An empty journal leaves no file")
        print("✅ Undo journal passed!\n")
    }

    // MARK: Writes that fail

    /// What stays true when a journal save, a preference write, the Dock or chflags fails: nothing
    /// changes before its entry is saved, and the journal holds an entry only for a change made.
    static func testSettingsWriteFailures() {
        print("Testing Settings when a write fails...")
        let dockKey = "dock:" + MacTweaksSettings.unusedDockApps.joined(separator: ",")
        let extensions = "pref:NSGlobalDomain:AppleShowAllExtensions"
        let live = MacTweaksJournal.FileSystem.live
        var noJournal = live
        noJournal.write = { _, _ in throw CocoaError(.fileWriteNoPermission) }

        // A journal that can't be saved stops a job's disable, the Dock's write and the Library flag.
        let unsaved = SettingsFixture("unsaved")
        unsaved.fileSystem = noJournal
        unsaved.setDock([("com.apple.Music", "Music"), ("com.example.editor", "Editor")])
        let unsavedResult = unsaved.apply(["media-keys", "dock-apple-apps", "show-library"])
        assertTrue(!unsaved.disabled.contains("com.apple.rcd") && !unsaved.launchctlCalls.contains { $0.first == "disable" },
                   "A journal that can't be saved first means no job is disabled")
        assertEqual(unsaved.dockIDs, ["com.apple.Music", "com.example.editor"], "...the Dock keeps its icons")
        assertEqual(MacTweaksSettings.Environment.live.isHidden(unsaved.home + "/Library"), true, "...~/Library stays hidden")
        assertTrue(unsavedResult.receipt.headline == "Nothing changed." && unsavedResult.receipt.problems.count == 3
                   && unsavedResult.receipt.problems.allSatisfy { $0.contains("couldn't save its undo journal") },
                   "...and the receipt says why for each: \(unsavedResult.receipt.problems)")

        // chflags refused: no entry stays for a change that didn't happen.
        let refused = SettingsFixture("library-refused")
        var refusing = refused.environment
        refusing.settings.setHidden = { _, _ in false }
        let refusedResult = MacTweaksSettings.apply(refused.rows.filter { $0.id == "show-library" }, env: refusing)
        assertTrue(refusedResult.receipt.problems.contains { $0.contains("didn't let Lightspot show ~/Library") }, "A refused chflags is a problem")
        assertTrue(refused.journal.json("library") == nil && refused.row(MacTweaksSettings.undoEverythingID) == nil,
                   "...and leaves no entry, nor an Undo everything row")
        // The first save fails, a later one works: the failed tweak's entry isn't saved with it.
        final class Count: @unchecked Sendable { var writes = 0 }
        let count = Count()
        let firstFails = SettingsFixture("first-save-fails")
        var once = live
        once.write = { url, data in
            count.writes += 1
            if count.writes == 1 { throw CocoaError(.fileWriteNoPermission) }
            try live.write(url, data)
        }
        firstFails.fileSystem = once
        let firstResult = firstFails.apply(["show-library", "dock-recents"])
        assertTrue(firstFails.journal.json("library") == nil && firstFails.journal.json("pref:com.apple.dock:show-recents") != nil,
                   "A tweak whose save failed leaves no entry in the next tweak's save")
        assertTrue(MacTweaksSettings.Environment.live.isHidden(firstFails.home + "/Library") == true && firstResult.receipt.headline == "Changed 1 setting.",
                   "...and only the other changed: \(firstResult.receipt.headline)")
        let dockCount = Count()
        let dockFirst = SettingsFixture("dock-first-save-fails")
        dockFirst.setDock([("com.apple.Music", "Music"), ("com.example.editor", "Editor")])
        var dockOnce = live
        dockOnce.write = { url, data in
            dockCount.writes += 1
            if dockCount.writes == 1 { throw CocoaError(.fileWriteNoPermission) }
            try live.write(url, data)
        }
        dockFirst.fileSystem = dockOnce
        dockFirst.apply(["dock-apple-apps", "file-extensions"])
        assertTrue(dockFirst.journal.json(dockKey) == nil && dockFirst.journal.json(extensions) != nil
                   && dockFirst.dockIDs == ["com.apple.Music", "com.example.editor"],
                   "...nor do the Dock's tiles when its save failed and a later one worked")

        // The Dock refuses the write: the entry is back as it was before this apply.
        let dock = SettingsFixture("dock-refused")
        dock.setDock([("com.apple.Music", "Music"), ("com.apple.TV", "TV"), ("com.example.editor", "Editor")])
        dock.apply(["dock-apple-apps"])
        let firstEntry = dock.journal.json(dockKey)
        assertTrue(firstEntry != nil, "The first removal is journaled")
        dock.setDock([("com.apple.news", "News"), ("com.example.editor", "Editor")])
        dock.failingWrites = ["com.apple.dock|persistent-apps"]
        let dockResult = dock.apply(["dock-apple-apps"])
        assertTrue(dockResult.receipt.problems.contains { $0.contains("The Dock didn't take the change.") }, "A refused Dock write is a problem")
        assertEqual(dock.journal.json(dockKey), firstEntry, "...and the entry is as it was: News, never taken out, isn't in it")
        let fresh = SettingsFixture("dock-refused-first")
        fresh.setDock([("com.apple.Music", "Music")])
        fresh.failingWrites = ["com.apple.dock|persistent-apps"]
        fresh.apply(["dock-apple-apps"])
        assertTrue(fresh.journal.json(dockKey) == nil && fresh.row(MacTweaksSettings.undoEverythingID) == nil, "With no entry before, a refused write leaves none")

        // A write that didn't take removes only the entry it made, and only while the user's value
        // is as it was.
        let failed = SettingsFixture("pref-failed")
        failed.failingWrites = ["NSGlobalDomain|AppleShowAllExtensions"]
        let failedResult = failed.apply(["file-extensions"])
        assertTrue(failedResult.receipt.problems.contains { $0.contains("didn't change") } && failed.journal.json(extensions) == nil,
                   "A write that didn't take leaves no entry")
        let replaced = SettingsFixture("pref-replaced")
        replaced.set("NSGlobalDomain", "AppleShowAllExtensions", .bool(false))
        replaced.writeReplacements = ["NSGlobalDomain|AppleShowAllExtensions": .string("maybe")]
        let replacedResult = replaced.apply(["file-extensions"])
        assertTrue(replacedResult.receipt.problems.contains { $0.contains("didn't change") }, "A write that stored something else didn't take")
        assertEqual(replaced.journal.entry(extensions)?.previous, .bool(false), "...but it changed the user's value, so the entry stays to put it back")
        let earlier = SettingsFixture("pref-earlier")
        earlier.set("NSGlobalDomain", "AppleShowAllExtensions", .bool(false))
        earlier.apply(["file-extensions"])
        earlier.set("NSGlobalDomain", "AppleShowAllExtensions", .int(0))
        earlier.failingWrites = ["NSGlobalDomain|AppleShowAllExtensions"]
        earlier.apply(["file-extensions"])
        assertEqual(earlier.journal.entry(extensions)?.previous, .bool(false), "A failed write never removes an entry an earlier apply made")

        // The first previous value survives a second apply after a change by hand.
        let twice = SettingsFixture("pref-twice")
        twice.set("NSGlobalDomain", "AppleShowAllExtensions", .bool(false))
        twice.apply(["file-extensions"])
        twice.set("NSGlobalDomain", "AppleShowAllExtensions", .int(0))
        twice.apply(["file-extensions"])
        assertEqual(twice.journal.entry(extensions)?.previous, .bool(false), "A second apply after a change by hand keeps the first previous value")
        _ = MacTweaksSettings.apply(twice.rows.filter { $0.id == "file-extensions" }, env: twice.environment)
        assertEqual(twice.value("NSGlobalDomain", "AppleShowAllExtensions"), .bool(false), "...and undo puts that one back")

        // A restore that fails keeps its entry, in a row's undo and in Undo everything; a retry
        // puts the first value back.
        let restore = SettingsFixture("pref-restore")
        restore.set("NSGlobalDomain", "AppleShowAllExtensions", .bool(false))
        restore.apply(["file-extensions"])
        restore.failingWrites = ["NSGlobalDomain|AppleShowAllExtensions"]
        var undo = MacTweaksSettings.apply(restore.rows.filter { $0.id == "file-extensions" }, env: restore.environment)
        assertTrue(undo.receipt.problems.contains { $0.contains("didn't go back") } && restore.journal.entry(extensions)?.previous == .bool(false),
                   "A row's undo that fails keeps the entry")
        undo = MacTweaksSettings.apply(restore.rows.filter { $0.id == MacTweaksSettings.undoEverythingID }, env: restore.environment)
        assertTrue(!undo.receipt.isSuccess && restore.journal.entry(extensions)?.previous == .bool(false), "...and so does Undo everything's")
        restore.failingWrites = []
        undo = MacTweaksSettings.apply(restore.rows.filter { $0.id == "file-extensions" }, env: restore.environment)
        assertTrue(undo.receipt.problems.isEmpty && restore.value("NSGlobalDomain", "AppleShowAllExtensions") == .bool(false) && restore.journal.isEmpty,
                   "A retry puts the first value back: \(undo.receipt.problems)")
        assertTrue(!undo.receipt.notes.contains(MacTweaksSettings.undoLaterNote), "...and an undo's receipt doesn't offer to undo it later")
        print("✅ Settings when a write fails passed!\n")
    }

    // MARK: State

    static func testSettingsState() {
        print("Testing Settings state...")
        let fx = SettingsFixture("state")
        fx.set("NSGlobalDomain", "NSAutomaticQuoteSubstitutionEnabled", .bool(false))
        assertEqual(fx.state("smart-punctuation"), .partly, "One key false, the other unset: partly (this Mac)")
        let smart = fx.row("smart-punctuation")
        assertTrue(smart?.undoes == false && smart?.items.map(\.target) == ["defaults write NSGlobalDomain NSAutomaticDashSubstitutionEnabled -bool false"],
                   "A Partly row's tick finishes it, writing only what isn't set yet (decision 2)")
        fx.set("com.apple.assistant.support", "Search Queries Data Sharing Status", .int(2))
        assertEqual(fx.state("improve-search"), .off, "A forced-type tweak whose own value matches but isn't locked is off")
        assertEqual(fx.row("improve-search")?.caveat, MacTweaksSettings.alreadyOffCaveat, "...and says it is already off but not locked")
        fx.set("com.apple.Safari", "UniversalSearchEnabled", .bool(false))
        fx.set("com.apple.Safari", "SuppressSearchSuggestions", .bool(true))
        assertEqual(fx.state("safari-suggestions"), .off, "Safari is judged by its forced value only")
        assertTrue(fx.row("safari-suggestions")?.caveat?.contains("Already off") == false, "...so its stub never claims it is off")
        fx.set("com.apple.applicationaccess", "allowDiagnosticSubmission", .bool(false))
        assertTrue(fx.state("analytics") == .off && fx.row("analytics")?.caveat == nil, "A restriction's own value does nothing")
        // Managed: another profile forces a key; ours isn't managed.
        fx.force("com.apple.applicationaccess", "allowDiagnosticSubmission", .bool(false))
        assertEqual(fx.state("analytics"), .managed, "A restriction another profile forces is Managed")
        assertTrue(fx.row("analytics")?.readOnly == true && fx.row("analytics")?.caveat == MacTweaksSettings.managedCaveat, "...read-only, and says why")
        fx.installed = MacTweaksProfile.Installed(on: true, ai: false, tweaks: ["analytics"])
        assertEqual(fx.state("analytics"), .on, "...and On when Lightspot's profile is the one forcing it")
        fx.force("com.apple.applicationaccess", "allowGameCenter", .bool(true))
        assertEqual(fx.state("game-center"), .managed, "A key forced the other way is Managed too")
        fx.force("com.apple.finder", "ShowPathbar", .bool(true))
        assertEqual(fx.state("path-bar"), .managed, "A forced user preference is Managed: a user write can't beat it")
        // Booleans the way apps read them.
        fx.set("com.apple.finder", "AppleShowAllFiles", .string("YES"))
        assertEqual(fx.state("hidden-files"), .on, "A YES written as a string counts as on")
        fx.set("com.apple.WindowManager", "StandardHideWidgets", .bool(true))
        fx.set("com.apple.WindowManager", "StageManagerHideWidgets", .bool(true))
        assertTrue(fx.state("desktop-widgets") == .on && fx.row("desktop-widgets")?.undoes == true, "Both widget keys true: On, and its tick undoes")
        // Versions.
        fx.os = (14, 6)
        assertEqual(fx.state("tile-margins"), .notOnThisMacOS, "A 15.0 tweak on macOS 14 is not on this macOS")
        assertTrue(fx.row("tile-margins")?.readOnly == true && fx.row("tile-margins")?.caveat == "Needs macOS 15 or later.", "...read-only, saying what it needs")
        fx.os = (13, 0)
        assertTrue(fx.state("file-extensions") == .off && fx.state("click-to-desktop") == .notOnThisMacOS,
                   "macOS 13 has the long-standing keys, not the WindowManager ones (decision 4)")
        fx.os = (27, 2)
        // The Dock: none of the apps in it and nothing journaled → On, nothing to undo.
        fx.setDock([("com.apple.finder.app", "Notes"), ("com.example.editor", "Editor")])
        assertEqual(fx.state("dock-apple-apps"), .on, "None of the apps in the Dock: On")
        assertTrue(fx.row("dock-apple-apps")?.readOnly == true && fx.row("dock-apple-apps")?.caveat?.contains("None of these apps are in your Dock.") == true,
                   "...read-only, with nothing to put back")
        fx.setDock([("com.apple.Music", "Music"), ("com.example.editor", "Editor")])
        assertTrue(fx.state("dock-apple-apps") == .off && fx.row("dock-apple-apps")?.items.map(\.target) == ["remove from the Dock: Music"],
                   "With Music in the Dock: Off, and the plan names it")
        // The Library folder.
        assertEqual(fx.state("show-library"), .off, "~/Library hidden: off")
        // The media keys: disabled and still loaded is only partly done.
        fx.disabled = ["com.apple.rcd"]
        fx.loaded = ["com.apple.rcd"]
        assertEqual(fx.state("media-keys"), .partly, "rcd disabled but loaded: partly")
        assertTrue(fx.row("media-keys")?.caveat?.contains("next login") == true, "...off from the next login, the row says")
        fx.loaded = []
        assertEqual(fx.state("media-keys"), .on, "...and On once it isn't loaded")
        print("✅ Settings state passed!\n")
    }

    // MARK: Plan

    static func testSettingsPlan() {
        print("Testing the Settings plan...")
        let fx = SettingsFixture("plan")
        fx.set("NSGlobalDomain", "NSAutomaticQuoteSubstitutionEnabled", .bool(false))
        fx.set("com.apple.finder", "ShowPathbar", .bool(true))
        fx.force("com.apple.finder", "ShowStatusBar", .bool(false))
        let rows = fx.rows
        func plan(_ ids: [String]) -> MacTweaksSettings.Plan { MacTweaksSettings.plan(rows.filter { ids.contains($0.id) }, fx.reading) }
        let notes = MacTweaksSettings.planNotes(ticked: rows.filter { ["file-extensions", "dock-recents", "analytics"].contains($0.id) }, context: fx.reading)
        assertTrue(notes.contains(MacTweaksSettings.sharedProfileNote), "The plan says the profile applies to every account (decision 6)")
        assertTrue(notes.contains { $0.hasPrefix("Finder and the Dock restart once each (killall Finder; killall Dock).") }, "...and which processes restart")
        assertTrue(notes.contains { $0.hasPrefix("System Settings asks you to approve one profile.") }, "...and that System Settings asks for the approval")
        assertEqual(plan(["file-extensions"]).apply, ["file-extensions"], "An Off tick applies")
        assertEqual(plan(["path-bar"]).undo, ["path-bar"], "An On tick undoes")
        assertTrue(notes.contains(MacTweaksSettings.undoLaterNote)
                   && !MacTweaksSettings.planNotes(ticked: rows.filter { $0.id == "path-bar" }, context: fx.reading).contains(MacTweaksSettings.undoLaterNote),
                   "An apply's plan says it can be undone later, an undo's doesn't")
        assertEqual(plan(["smart-punctuation"]).apply, ["smart-punctuation"], "A Partly tick finishes it")
        assertTrue(plan([]).apply.isEmpty && plan([]).undo.isEmpty && plan([]).profile == nil, "An unticked Partly tweak stays as it is")
        let managed = plan(["status-bar"])
        assertTrue(managed.apply.isEmpty && managed.skipped.first?.contains("another configuration profile") == true, "A managed tweak never changes")
        // Restarts: deduplicated, in order, only for local tweaks.
        assertEqual(plan(["file-extensions", "hidden-files", "dock-recents", "autocorrect", "analytics"]).restarts, ["Finder", "Dock"],
                    "Finder and the Dock once each, nothing for typing or the profile")
        // The profile: keeps Apple Intelligence as in force.
        assertEqual(plan(["analytics"]).profile, MacTweaksProfile.Contents(ai: nil, tweaks: ["analytics"]), "A profile tweak needs a profile")
        let all = Set(Catalog.availableFeatures(os: fx.os).map(\.id))
        fx.installed = MacTweaksProfile.Installed(on: true, ai: true, kept: ["siri"], tweaks: ["lookup-suggestions"], features: all)
        let withAI = MacTweaksSettings.plan(fx.rows.filter { $0.id == "analytics" }, fx.reading)
        assertEqual(withAI.profile, MacTweaksProfile.Contents(ai: ["siri"], tweaks: ["analytics", "lookup-suggestions"]),
                    "Adding a tweak keeps Apple Intelligence and the tweaks already in the profile")
        let undoHeld = MacTweaksSettings.plan(fx.rows.filter { $0.id == "lookup-suggestions" }, fx.reading)
        assertTrue(undoHeld.profile == nil, "A held tweak whose key isn't forced reads off; ticking it changes nothing in the profile")
        fx.force("com.apple.lookup.shared", "LookupSuggestionsDisabled", .bool(true))
        let undo = MacTweaksSettings.plan(fx.rows.filter { $0.id == "lookup-suggestions" }, fx.reading)
        assertEqual(undo.profile, MacTweaksProfile.Contents(ai: ["siri"], tweaks: []), "Undoing it takes it out, Apple Intelligence kept")
        // A stale profile: the features it didn't know stay on, as they are in force (decision 3).
        let stale = MacTweaksProfile.Installed(on: true, ai: true, kept: ["siri"], tweaks: [], features: all.subtracting(["writing-tools"]))
        assertEqual(MacTweaksSettings.aiInForce(stale, os: fx.os), ["siri", "writing-tools"], "A stale profile keeps the new features on")
        fx.installed = stale
        assertTrue(MacTweaksSettings.plan(fx.rows.filter { $0.id == "file-extensions" }, fx.reading).profile == nil,
                   "Staleness alone never reinstalls the profile")
        // Removal when nothing would be left.
        fx.forcedValues = [:]
        fx.installed = MacTweaksProfile.Installed(on: true, ai: false, tweaks: ["analytics", "future-tweak"])
        fx.force("com.apple.applicationaccess", "allowDiagnosticSubmission", .bool(false))
        let removal = MacTweaksSettings.plan(fx.rows.filter { $0.id == "analytics" }, fx.reading)
        assertTrue(removal.profile?.isEmpty == true && removal.dropped == ["future-tweak"],
                   "Undoing the last tweak removes the profile (an unknown ID can't be rebuilt), and the plan names the unknown one")
        assertTrue(MacTweaksSettings.planNotes(ticked: fx.rows.filter { $0.id == "analytics" }, context: fx.reading)
            .contains("Lightspot asks for your administrator password to remove its profile."), "...and the plan says the password removes it")
        // Commands for both directions, from the journal.
        var journal = MacTweaksJournal()
        journal.recordIfAbsent("pref:com.apple.finder:ShowPathbar", .pref(tweak: "path-bar", date: fx.clock, domain: "com.apple.finder",
                                                                          key: "ShowPathbar", previous: .int(0), restart: ["Finder"]))
        var r = fx.reading
        r.journal = journal
        assertEqual(MacTweaksSettings.commands(MacTweaksSettings.tweak("path-bar")!, undoing: true, r), ["defaults write com.apple.finder ShowPathbar -int 0"],
                    "Undo writes back the recorded value")
        r.journal = MacTweaksJournal()
        assertEqual(MacTweaksSettings.commands(MacTweaksSettings.tweak("path-bar")!, undoing: true, r), ["defaults delete com.apple.finder ShowPathbar"],
                    "...or deletes the key when Lightspot recorded nothing")
        assertTrue(MacTweaksSettings.outcome(MacTweaksSettings.tweak("path-bar")!, .on, r).contains("Lightspot didn't make this change"),
                   "...and the plan says the setting wasn't Lightspot's")
        // The plan shows before anything runs: what each tick will do, never "Applied".
        assertEqual(MacTweaksSettings.outcome(MacTweaksSettings.tweak("path-bar")!, .off, r), "Turns on", "An Off row's plan says it turns on")
        assertEqual(MacTweaksSettings.outcome(MacTweaksSettings.tweak("path-bar")!, .partly, r), "Finishes", "...a Partly one that it finishes")
        assertTrue(MacTweaksSettings.outcome(MacTweaksSettings.tweak("path-bar")!, .on, r).hasPrefix("Undoes"), "...an On one that it undoes")
        assertTrue(fx.rows.allSatisfy { !$0.outcome.hasPrefix("Applied") && !$0.outcome.hasPrefix("Undone") && !$0.outcome.hasPrefix("Finished") },
                   "No plan row speaks of a change as made: \(Set(fx.rows.map(\.outcome)))")
        print("✅ Settings plan passed!\n")
    }

    // MARK: Apply and undo on scratch cfprefsd domains (AC 2, AC 4)

    static func testSettingsScratchDomains() {
        print("Testing Settings on scratch preference domains...")
        let run = "settings-\(getpid())"
        let fx = SettingsFixture("scratch")
        let store = PreferenceStore.scratch(run: run)
        let ids = ["file-extensions", "hidden-files", "dock-delay", "search-this-folder", "smart-punctuation", "ds-store", "autocorrect"]
        let domains = Set(ids.compactMap { MacTweaksSettings.tweak($0) }.flatMap(\.changes).compactMap { change -> String? in
            if case .pref(let domain, _, _) = change { return domain }
            return nil
        })
        let scratch = domains.map { PreferenceStore.scratchDomain($0, run: run) }
        // Every key removed through cfprefsd, then the domain itself (`defaults delete`, or the
        // daemon writes an empty file back later), then its file.
        func cleanup() {
            for name in scratch {
                let domain = name as CFString
                for key in (CFPreferencesCopyKeyList(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String]) ?? [] {
                    CFPreferencesSetValue(key as CFString, nil, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
                }
                CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
                _ = CleanDevMacEngine.run("/usr/bin/defaults", ["delete", name], timeout: 10)
                try? FileManager.default.removeItem(atPath: NSHomeDirectory() + "/Library/Preferences/\(name).plist")
            }
        }
        cleanup()
        defer { cleanup() }
        // An assertion exits at once, skipping the defer: the exit cleanups run it too.
        atExit { cleanup() }
        assertTrue(scratch.allSatisfy { $0.hasPrefix("com.lightspot.test.") }, "Every domain this test writes is a scratch domain")
        func raw(_ domain: String, _ key: String) -> CFPropertyList? {
            let name = PreferenceStore.scratchDomain(domain, run: run) as CFString
            CFPreferencesSynchronize(name, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            return CFPreferencesCopyValue(("LightspotTest." + key) as CFString, name, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        }
        func kind(_ value: CFPropertyList?) -> String {
            guard let value else { return "unset" }
            if CFGetTypeID(value) == CFBooleanGetTypeID() { return "bool \((value as! Bool))" }
            if CFGetTypeID(value) == CFNumberGetTypeID() {
                let number = value as! CFNumber
                if !CFNumberIsFloatType(number) { return "int \((value as! NSNumber).int64Value)" }
                return (CFNumberGetType(number) == .float32Type ? "float32 " : "float64 ") + "\((value as! NSNumber).floatValue)"
            }
            if CFGetTypeID(value) == CFStringGetTypeID() { return "string \(value as! String)" }
            return "other"
        }
        // Starting values: unset, an int for a bool key, a 32-bit real, a string, a partly applied pair, a bool.
        _ = store.write("com.apple.finder", "AppleShowAllFiles", .int(0))
        _ = store.write("com.apple.dock", "autohide-delay", PreferenceValue(NSNumber(value: Float(0.5))))
        _ = store.write("com.apple.finder", "FXDefaultSearchScope", .string("SCev"))
        _ = store.write("NSGlobalDomain", "NSAutomaticQuoteSubstitutionEnabled", .bool(false))
        _ = store.write("NSGlobalDomain", "NSAutomaticSpellingCorrectionEnabled", .bool(true))
        assertEqual(kind(raw("NSGlobalDomain", "AppleShowAllExtensions")), "unset", "A key that starts unset")
        assertTrue(store.read("NSGlobalDomain", "AppleLanguages") == nil && store.read("com.apple.finder", "AppleLanguages") == nil,
                   "A scratch read never falls back to the real global domain (the keys are prefixed too)")
        var env = fx.environment
        env.settings.preferences = store
        let reading = MacTweaksSettings.read(env)
        let shown = MacTweaksSettings.rows(reading)
        assertEqual(MacTweaksSettings.state(MacTweaksSettings.tweak("smart-punctuation")!, reading), .partly, "The scratch pair reads partly")
        let result = MacTweaksSettings.apply(shown.filter { ids.contains($0.id) }, env: env)
        assertTrue(result.receipt.problems.isEmpty, "Apply has no problems: \(result.receipt.problems)")
        assertEqual(kind(raw("NSGlobalDomain", "AppleShowAllExtensions")), "bool true", "Written through cfprefsd and read back")
        assertEqual(kind(raw("com.apple.finder", "AppleShowAllFiles")), "bool true", "...an int 0 becomes the tweak's bool")
        assertEqual(kind(raw("com.apple.dock", "autohide-delay")), "float64 0.0", "...the real becomes 0")
        assertEqual(kind(raw("com.apple.finder", "FXDefaultSearchScope")), "string SCcf", "...the string changes")
        assertEqual(kind(raw("NSGlobalDomain", "NSAutomaticDashSubstitutionEnabled")), "bool false", "...the partly tweak is finished")
        assertEqual(fx.killed, ["Finder", "Dock"], "Finder and the Dock restart once each, typing restarts nothing (AC 4)")
        let journal = fx.journal
        assertEqual(journal.entry("pref:com.apple.finder:AppleShowAllFiles")?.previous, .int(0), "The journal keeps the int")
        assertTrue(journal.entry("pref:NSGlobalDomain:AppleShowAllExtensions") != nil && journal.entry("pref:NSGlobalDomain:AppleShowAllExtensions")?.previous == nil,
                   "...and that the key was unset")
        assertTrue(journal.entry("pref:NSGlobalDomain:NSAutomaticQuoteSubstitutionEnabled") == nil, "...and nothing for a key Lightspot didn't write")

        // Undo each row: the exact value and type come back, an unset key goes back to unset.
        fx.killed = []
        let again = MacTweaksSettings.rows(MacTweaksSettings.read(env))
        let undone = MacTweaksSettings.apply(again.filter { ["file-extensions", "hidden-files", "dock-delay"].contains($0.id) }, env: env)
        assertTrue(undone.receipt.problems.isEmpty && again.first { $0.id == "hidden-files" }?.undoes == true, "On rows undo: \(undone.receipt.problems)")
        assertEqual(kind(raw("NSGlobalDomain", "AppleShowAllExtensions")), "unset", "An unset key is unset again")
        assertEqual(kind(raw("com.apple.finder", "AppleShowAllFiles")), "int 0", "The int comes back an int")
        assertEqual(kind(raw("com.apple.dock", "autohide-delay")), "float32 0.5", "The 32-bit real comes back 32-bit")
        assertEqual(fx.killed, ["Finder", "Dock"], "An undo restarts what it needs too")

        // Undo everything puts back only what Lightspot changed.
        let undoRow = MacTweaksSettings.rows(MacTweaksSettings.read(env)).filter { $0.id == MacTweaksSettings.undoEverythingID }
        assertEqual(undoRow.count, 1, "Undo everything is offered while the journal holds entries")
        let all = MacTweaksSettings.apply(undoRow, env: env)
        assertTrue(all.receipt.isSuccess && all.receipt.headline == "Everything Lightspot changed is back.", "Undo everything: \(all.receipt.problems)")
        assertEqual(kind(raw("com.apple.finder", "FXDefaultSearchScope")), "string SCev", "The string is back")
        assertEqual(kind(raw("com.apple.desktopservices", "DSDontWriteNetworkStores")), "unset", "Both .DS_Store keys are unset again")
        assertEqual(kind(raw("com.apple.desktopservices", "DSDontWriteUSBStores")), "unset", "...the USB one too")
        assertEqual(kind(raw("NSGlobalDomain", "NSAutomaticDashSubstitutionEnabled")), "unset", "The key Lightspot finished is unset again")
        assertEqual(kind(raw("NSGlobalDomain", "NSAutomaticQuoteSubstitutionEnabled")), "bool false", "...and the owner's own one stays")
        assertEqual(kind(raw("NSGlobalDomain", "NSAutomaticSpellingCorrectionEnabled")), "bool true", "The bool is back")
        assertTrue(!FileManager.default.fileExists(atPath: fx.journalURL.path), "Nothing left to undo: the journal file is gone")
        cleanup()
        // cfprefsd flushes on its own schedule: give it a moment, then look.
        usleep(1_500_000)
        cleanup()
        let left = ((try? FileManager.default.contentsOfDirectory(atPath: NSHomeDirectory() + "/Library/Preferences")) ?? [])
            .filter { $0.hasPrefix("com.lightspot.test.\(run).") }
        assertTrue(left.isEmpty, "The scratch domains are gone: \(left)")
        print("✅ Settings on scratch domains passed!\n")
    }

    // MARK: Music and the media keys (AC 6)

    static func testSettingsMusicAndKeys() {
        print("Testing Music's launch entry and the media keys...")
        let fx = SettingsFixture("music")
        let env = fx.environment
        let first = fx.musicLabel
        assertEqual(MacTweaksSettings.musicLabel(env), first, "The label comes from the inodes of Music.app and its executable")
        assertTrue(first?.hasPrefix("application.com.apple.Music.") == true, "...in launchd's form")
        var big = env
        big.settings.inode = { $0.hasSuffix("/Music") ? 1_152_921_500_311_889_670 : 1_152_921_500_311_889_665 }
        assertEqual(MacTweaksSettings.musicLabel(big), "application.com.apple.Music.1152921500311889665.1152921500311889670",
                    "19-digit inodes come out whole (this Mac's on 27.2)")
        fx.disabled = ["com.example.unrelated"]
        fx.loaded = [first!]
        // Apply: journaled, disabled, booted out.
        var result = fx.apply(["music-launches"])
        assertTrue(fx.disabled.contains(first!) && !fx.loaded.contains(first!) && result.receipt.problems.isEmpty,
                   "Applying disables Music's entry and closes the running app")
        assertEqual(fx.state("music-launches"), .on, "...and it reads On")
        assertEqual(fx.journal.entry("service:" + first!)?.wasDisabled, false, "...journaled as enabled before")
        // A macOS update replaces Music: a new label, the old one still disabled → Partly.
        let executable = fx.root + "/System/Applications/Music.app/Contents/MacOS/Music"
        try? FileManager.default.moveItem(atPath: executable, toPath: fx.base + "/old-Music")
        FileManager.default.createFile(atPath: executable, contents: Data("replacement".utf8))
        let second = fx.musicLabel!
        assertTrue(second != first && fx.state("music-launches") == .partly, "Replacing Music changes its label and leaves the tweak partly")
        assertTrue(fx.row("music-launches")?.caveat?.contains("macOS updated Music") == true, "...and the row says why")
        result = fx.apply(["music-launches"])
        assertTrue(fx.disabled.contains(second) && fx.journal.json("service:" + first!) != nil && fx.journal.json("service:" + second) != nil,
                   "Ticking it again stops the new one and keeps the old entry for undo")
        // Undo everything restores both, and leaves the unrelated job alone.
        fx.failing["enable \(first!)"] = 5
        result = MacTweaksSettings.apply(fx.rows.filter { $0.id == MacTweaksSettings.undoEverythingID }, env: fx.environment)
        assertTrue(fx.disabled.contains(first!) && !fx.disabled.contains(second) && fx.journal.json("service:" + first!) != nil
                   && fx.journal.json("service:" + second) == nil && !result.receipt.isSuccess,
                   "A failed undo keeps only the failed entry for a retry")
        fx.failing = [:]
        result = MacTweaksSettings.apply(fx.rows.filter { $0.id == MacTweaksSettings.undoEverythingID }, env: fx.environment)
        assertTrue(fx.disabled == ["com.example.unrelated"] && fx.journal.isEmpty, "The retry restores both and leaves unrelated jobs alone")
        fx.disabled = ["com.apple.rcd"]
        assertTrue(fx.state("media-keys") == .on && fx.row("media-keys")?.undoes == true, "rcd already off: On, and its tick would undo")
        // The media keys: a bootout macOS refuses leaves them off from the next login, a change
        // made rather than a failure.
        fx.disabled = []
        fx.loaded = ["com.apple.rcd"]
        assertEqual(fx.row("media-keys")?.items.map(\.target), ["launchctl disable gui/501/com.apple.rcd", "launchctl bootout gui/501/com.apple.rcd"],
                    "The plan lists disable and bootout as two items")
        fx.failing["bootout com.apple.rcd"] = 150
        result = fx.apply(["media-keys"])
        assertTrue(fx.disabled.contains("com.apple.rcd") && fx.loaded.contains("com.apple.rcd"), "A refused bootout still leaves rcd disabled")
        assertTrue(result.receipt.headline == "Changed 1 setting." && result.receipt.isSuccess && result.receipt.problems.isEmpty
                   && result.receipt.lines.contains { $0.contains("off from your next login") },
                   "...counted as changed, the receipt saying it stops from the next login: \(result.receipt.lines) \(result.receipt.problems)")
        assertEqual(fx.state("media-keys"), .partly, "...so it reads partly until then")
        assertEqual(fx.journal.entry("service:com.apple.rcd")?.plist, "/System/Library/LaunchAgents/com.apple.rcd.plist", "The journal keeps rcd's plist")
        // Undo: enable, then bootstrap the plist when it isn't loaded.
        fx.failing = [:]
        fx.loaded = []
        fx.launchctlCalls = []
        let rcdRows = fx.rows.filter { $0.id == "media-keys" }
        assertTrue(rcdRows.first?.undoes == true, "rcd off: its tick undoes")
        // launchctl enable leaves an "enabled" override where there was none: the plan and the
        // receipt say so, and the undo still runs as it did.
        assertTrue(MacTweaksSettings.planNotes(ticked: rcdRows, context: fx.reading).contains(MacTweaksSettings.enabledRecordPlanNote),
                   "The undo's plan says launchd keeps an \"enabled\" record")
        result = MacTweaksSettings.apply(rcdRows, env: fx.environment)
        assertTrue(!fx.disabled.contains("com.apple.rcd") && fx.launchctlCalls.contains(["bootstrap", "gui/501", "/System/Library/LaunchAgents/com.apple.rcd.plist"]),
                   "Restoring enables rcd and bootstraps its plist")
        assertTrue(result.receipt.notes.contains(MacTweaksSettings.enabledRecordReceiptNote) && fx.launchctlCalls.contains(["enable", "gui/501/com.apple.rcd"]),
                   "...and its receipt says launchd keeps that record: \(result.receipt.notes)")
        assertTrue(fx.journal.isEmpty, "...and its entry goes")
        // A bootstrap macOS refuses: enabled, back from the next login, counted as undone.
        fx.apply(["media-keys"])
        assertEqual(fx.row("media-keys")?.items.map(\.target), ["launchctl enable gui/501/com.apple.rcd", "launchctl bootstrap gui/501 /System/Library/LaunchAgents/com.apple.rcd.plist"],
                    "The undo lists enable and bootstrap as two items")
        fx.failing["bootstrap com.apple.rcd"] = 5
        result = MacTweaksSettings.apply(fx.rows.filter { $0.id == "media-keys" }, env: fx.environment)
        assertTrue(!fx.disabled.contains("com.apple.rcd") && result.receipt.headline == "Undid 1 setting." && result.receipt.problems.isEmpty
                   && result.receipt.lines.contains { $0.contains("back from your next login") } && fx.journal.isEmpty,
                   "A refused bootstrap still undoes it, back from the next login: \(result.receipt.lines) \(result.receipt.problems)")
        fx.failing = [:]
        // A row's undo of a job that was off before Lightspot: the plan and the receipt say it is
        // left as it was, and the check expects it still off.
        var offBefore = MacTweaksJournal()
        offBefore.recordIfAbsent("service:com.apple.rcd", .service(tweak: "media-keys", date: fx.clock, label: "com.apple.rcd", wasDisabled: true, plist: nil))
        try? offBefore.saveAhead(url: fx.journalURL)
        fx.disabled = ["com.apple.rcd"]
        let keptRow = fx.row("media-keys")
        assertTrue(keptRow?.outcome == "Leaves it as it was: it was off before Lightspot" && keptRow?.items.map(\.target) == ["com.apple.rcd was off before Lightspot: it stays off"],
                   "The plan says undoing it leaves it as it was: \(String(describing: keptRow?.outcome))")
        result = MacTweaksSettings.apply([keptRow!], env: fx.environment)
        assertTrue(result.receipt.headline == "Nothing changed." && result.receipt.isSuccess && result.receipt.problems.isEmpty
                   && result.receipt.lines.contains { $0.contains("left as it was") } && fx.disabled.contains("com.apple.rcd") && fx.journal.isEmpty
                   && !result.receipt.notes.contains(MacTweaksSettings.enabledRecordReceiptNote),
                   "...and the receipt says so, never 'still on', and no \"enabled\" record since nothing was enabled: \(result.receipt.headline) \(result.receipt.lines) \(result.receipt.problems)")
        // An entry that says it was off before is left off.
        var journal = MacTweaksJournal()
        journal.recordIfAbsent("service:com.apple.rcd", .service(tweak: "media-keys", date: fx.clock, label: "com.apple.rcd", wasDisabled: true, plist: nil))
        try? journal.saveAhead(url: fx.journalURL)
        fx.disabled = ["com.apple.rcd"]
        _ = MacTweaksSettings.apply(fx.rows.filter { $0.id == MacTweaksSettings.undoEverythingID }, env: fx.environment)
        assertTrue(fx.disabled.contains("com.apple.rcd") && fx.journal.isEmpty, "A job that was off before Lightspot stays off after undo")
        // No Music: nothing disabled, the row read-only.
        try? FileManager.default.removeItem(atPath: fx.root + "/System/Applications/Music.app")
        fx.disabled = []
        assertTrue(fx.row("music-launches")?.readOnly == true && fx.row("music-launches")?.caveat?.contains("couldn't find Music") == true,
                   "Without Music.app the row is read-only")
        print("✅ Music and the media keys passed!\n")
    }

    // MARK: The Dock and the Library folder (AC 5)

    static func testSettingsDockAndLibrary() {
        print("Testing the Dock and the Library folder...")
        let fx = SettingsFixture("dock")
        let apps: [(String?, String)] = [("com.apple.finder.notes", "Notes"), ("com.apple.Music", "Music"), (nil, "spacer"),
                                         ("com.apple.TV", "TV"), ("com.example.editor", "Editor")]
        fx.setDock(apps)
        let before = fx.value("com.apple.dock", "persistent-apps")
        // Clear Dock Icons: the backup first, then the empty Dock, then one restart.
        final class Restarts: @unchecked Sendable { var count = 0 }
        let restarts = Restarts()
        var dock = MacTweaksDock.Environment(preferences: fx.store, fileSystem: .live, backupURL: MacTweaksDock.backupURL(home: fx.home),
                                             restartDock: { restarts.count += 1 })
        var failing = dock
        var fs = MacTweaksJournal.FileSystem.live
        fs.write = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        failing.fileSystem = fs
        if case .backupFailed = MacTweaksDock.clear(failing) {} else { assertTrue(false, "A backup that can't be written stops the clear") }
        assertTrue(fx.value("com.apple.dock", "persistent-apps") == before && restarts.count == 0, "...and nothing is cleared")
        assertEqual(MacTweaksDock.clear(dock), .cleared(5), "Clear Dock Icons saves the icons, then clears them")
        assertTrue(fx.dockIDs.isEmpty && restarts.count == 1, "...the Dock is empty and restarted once")
        assertTrue(FileManager.default.fileExists(atPath: dock.backupURL.path), "...and the backup is in Application Support")
        let backup = FileManager.default.contents(atPath: dock.backupURL.path)
        assertEqual(MacTweaksDock.clear(dock), .alreadyEmpty, "Clearing an empty Dock does nothing")
        assertEqual(FileManager.default.contents(atPath: dock.backupURL.path), backup, "...and keeps the backup")
        // Restore into the empty Dock: exactly as it was.
        assertEqual(MacTweaksDock.restore(dock), .restored(5), "Restore Dock Icons puts every icon back")
        assertTrue((fx.value("com.apple.dock", "persistent-apps")?.object as? NSArray) == (before?.object as? NSArray), "...exactly, spacer included")
        assertTrue(!FileManager.default.fileExists(atPath: dock.backupURL.path), "...and the backup goes")
        assertEqual(MacTweaksDock.restore(dock), .nothingToRestore, "With no backup, Restore does nothing")
        // Restore after icons were added: the missing ones at their places, the new one kept.
        _ = MacTweaksDock.clear(dock)
        fx.setDock([("com.example.new", "New")])
        dock.preferences = fx.store
        assertEqual(MacTweaksDock.restore(dock), .restored(4), "Restoring into a Dock with new icons adds the missing apps")
        assertEqual(fx.dockIDs, ["com.apple.finder.notes", "com.apple.Music", "com.example.new", "com.apple.TV", "com.example.editor"],
                    "...each at its old position, the new one kept, no spacer into a Dock that isn't empty")
        // The quick actions: sentinels resolved by QuickActionsProvider, no password, the legacy one-liner mapped.
        let clear = MacTweaks.actions.first { $0.name == "Clear Dock Icons" }
        let restore = MacTweaks.actions.first { $0.name == "Restore Dock Icons" }
        assertTrue(clear?.script == MacTweaksDock.clearScript && restore?.script == MacTweaksDock.restoreScript, "Both are internal: actions")
        assertTrue(!QuickActionsProvider.requiresAdministratorPrivileges(script: MacTweaksDock.clearScript)
                   && !QuickActionsProvider.requiresAdministratorPrivileges(script: MacTweaksDock.restoreScript), "...needing no password")
        assertEqual(MacTweaksDock.action(forScript: "defaults write com.apple.dock persistent-apps -array && killall Dock"), .clear,
                    "1.3.x's one-liner, which search history may replay, runs the new Clear with its backup")
        assertTrue(MacTweaksDock.action(forScript: MacTweaksDock.clearScript) == .clear && MacTweaksDock.action(forScript: MacTweaksDock.restoreScript) == .restore
                   && MacTweaksDock.action(forScript: "killall Dock") == nil, "...and each sentinel its own action")
        assertEqual(QuickActionsProvider.shared.search(SearchQuery("restore dock")).first?.title, "Restore Dock Icons", "'restore dock' finds it")
        // Clear, add an app, clear again, restore: the first backup's icons and the new app come back.
        fx.setDock([("com.apple.finder.notes", "Notes"), ("com.apple.Music", "Music"), (nil, "spacer")])
        assertEqual(MacTweaksDock.clear(dock), .cleared(3), "A first clear saves three icons")
        fx.setDock([("com.apple.Terminal", "Terminal"), ("com.apple.Music", "Music"), (nil, "spacer")])
        assertEqual(MacTweaksDock.clear(dock), .cleared(3), "A second clear before any restore")
        assertEqual(MacTweaksDock.restore(dock), .restored(4), "Restore brings back the first clear's icons and the new app")
        assertEqual(fx.dockIDs, ["com.apple.finder.notes", "com.apple.Music", nil, "com.apple.Terminal"],
                    "...the first backup as it was, the new app after it, Music and the spacer once each")
        // A Restore the Dock refuses keeps the backup for the next one.
        assertEqual(MacTweaksDock.clear(dock), .cleared(4), "Cleared again")
        fx.failingWrites = ["com.apple.dock|persistent-apps"]
        assertEqual(MacTweaksDock.restore(dock), .notWritten, "A Restore the Dock refuses says so")
        assertTrue(FileManager.default.fileExists(atPath: dock.backupURL.path), "...and keeps the backup")
        fx.failingWrites = []
        assertEqual(MacTweaksDock.restore(dock), .restored(4), "...so the next Restore puts everything back")
        // What the two rows say before ↵: a snapshot, read off the keystroke path (invariant 0).
        final class Flag: @unchecked Sendable { var on = false }
        let backupFlag = Flag()
        let status = MacTweaksDock.Status { backupFlag.on }
        assertTrue(status.subtitle(for: .restore) == nil, "Before its first read, a row keeps its own subtitle")
        status.refreshNow()
        assertEqual(status.subtitle(for: .restore), MacTweaksDock.noBackupSubtitle, "With no backup, Restore Dock Icons says so before ↵")
        assertTrue(status.subtitle(for: .clear) == nil, "...and Clear keeps its own subtitle")
        backupFlag.on = true
        status.record(.cleared(2), for: .clear)
        assertTrue(status.subtitle(for: .restore) == nil && status.subtitle(for: .clear) == nil, "Once a Clear saved a backup, both keep their own")
        status.record(.notWritten, for: .restore)
        assertTrue(status.subtitle(for: .restore)?.contains("The backup is kept") == true, "A Restore the Dock refused says so on its row")
        status.record(.backupFailed("disk full"), for: .clear)
        assertTrue(status.subtitle(for: .clear)?.contains("cleared nothing (disk full)") == true, "...and so does a Clear that couldn't save the icons")
        status.record(.cleared(1), for: .clear)
        assertTrue(status.subtitle(for: .clear) == nil, "...until it works")
        let backupPath = dock.backupURL.path
        let runStatus = MacTweaksDock.Status { FileManager.default.fileExists(atPath: backupPath) }
        MacTweaksDock.run(.restore, env: dock, status: runStatus)
        assertEqual(runStatus.subtitle(for: .restore), MacTweaksDock.noBackupSubtitle, "Running Restore with no backup leaves its row saying there is none")
        // The Dock-removal tweak: journaled tiles, put back at their positions.
        let tweak = SettingsFixture("dock-tweak")
        tweak.setDock(apps)
        var result = tweak.apply(["dock-apple-apps"])
        assertEqual(tweak.dockIDs, ["com.apple.finder.notes", nil, "com.example.editor"], "The tweak takes out Music and TV, keeping the rest in order")
        assertEqual(tweak.journal.entry("dock:" + MacTweaksSettings.unusedDockApps.joined(separator: ","))?.tiles?.map(\.index), [1, 3],
                    "...journaling where they were")
        assertEqual(tweak.killed, ["Dock"], "...and restarts the Dock")
        assertTrue(result.receipt.lines.first == "Applied: Remove unused Apple apps from the Dock." && result.receipt.notes.contains(MacTweaksSettings.undoLaterNote),
                   "The receipt names it on one line per kind, and says it can be undone later: \(result.receipt.lines)")
        let rows = tweak.rows.filter { $0.id == "dock-apple-apps" }
        assertTrue(rows.first?.undoes == true && rows.first?.readOnly == false, "Lightspot's own removal can be undone")
        result = MacTweaksSettings.apply(rows, env: tweak.environment)
        assertEqual(tweak.dockIDs, apps.map(\.0), "Undo puts them back where they were: \(result.receipt.problems)")
        assertTrue(result.receipt.lines.first == "Undone: Remove unused Apple apps from the Dock." && !result.receipt.notes.contains(MacTweaksSettings.undoLaterNote),
                   "...and its receipt says undone, with nothing to undo later: \(result.receipt.lines) \(result.receipt.notes)")
        // Removed, dragged back, removed again: journaled once, so undo puts it back once.
        let again = SettingsFixture("dock-again")
        again.setDock([("com.apple.finder.notes", "Notes"), ("com.apple.Music", "Music"), ("com.example.editor", "Editor")])
        again.apply(["dock-apple-apps"])
        again.setDock([("com.apple.finder.notes", "Notes"), ("com.example.editor", "Editor"), ("com.apple.Music", "Music")])
        again.apply(["dock-apple-apps"])
        assertEqual(again.journal.entry("dock:" + MacTweaksSettings.unusedDockApps.joined(separator: ","))?.tiles?.map(\.index), [1],
                    "An app taken out twice is journaled once, at its first place")
        _ = MacTweaksSettings.apply(again.rows.filter { $0.id == "dock-apple-apps" }, env: again.environment)
        assertEqual(again.dockIDs, ["com.apple.finder.notes", "com.apple.Music", "com.example.editor"], "...so undo puts it back once")
        let music = MacTweaksDock.encode(SettingsFixture.tile("com.apple.Music", "Music"))!
        let reinserted = MacTweaksDock.reinserted([.init(index: 0, label: "Music", plist: music), .init(index: 2, label: "Music", plist: music)],
                                                  into: [SettingsFixture.tile("com.example.editor", "Editor")])
        assertEqual(reinserted.compactMap(MacTweaksDock.bundleID), ["com.apple.Music", "com.example.editor"], "Two tiles for one app go back once")
        // The Library folder (a real temp folder's hidden flag).
        let library = tweak.home + "/Library"
        let live = MacTweaksSettings.Environment.live
        assertEqual(live.isHidden(library), true, "The fixture's Library starts hidden")
        result = tweak.apply(["show-library"])
        assertTrue(live.isHidden(library) == false && tweak.journal.entry("library")?.wasHidden == true, "Show the Library folder clears the flag, journaled")
        result = MacTweaksSettings.apply(tweak.rows.filter { $0.id == "show-library" }, env: tweak.environment)
        assertTrue(live.isHidden(library) == true && tweak.journal.entry("library") == nil, "...and undo hides it again")
        print("✅ The Dock and the Library folder passed!\n")
    }


    // MARK: The Dock's restart, checked (1.4.0 QA: Restore 4 s after Clear emptied the Dock)

    static func testDockRestartChecked() {
        print("Testing the Dock's restart, checked in the Dock that comes up...")
        let apps: [(String?, String)] = [("com.google.Chrome", "Chrome"), (nil, "spacer"), ("com.apple.Music", "Music"),
                                         ("com.apple.TV", "TV"), ("com.example.editor", "Editor")]
        let fx = SettingsFixture("dock-restart")
        fx.setDock(apps)
        let original = fx.value("com.apple.dock", "persistent-apps")
        let dock = FakeDock(fx)
        var env = MacTweaksDock.Environment(preferences: fx.store, fileSystem: .live, backupURL: MacTweaksDock.backupURL(home: fx.home),
                                            restartDock: { dock.kill() })
        env.now = { fx.clock }
        env.runningDock = { dock.running }
        env.pause = { dock.pause($0) }
        dock.backupURL = env.backupURL
        let exact = { (fx.value("com.apple.dock", "persistent-apps")?.object as? NSArray) == (original?.object as? NSArray) }

        // The signature a check compares: apps, or a tile's kind, in order.
        assertEqual(MacTweaksDock.signature(MacTweaksDock.tiles(original)),
                    ["com.google.Chrome", "(spacer-tile)", "com.apple.Music", "com.apple.TV", "com.example.editor"], "A check compares apps and spacers in order")

        // Clear on a Dock that has long run: written, one restart, checked in the new Dock.
        dock.started = fx.clock.addingTimeInterval(-600)
        assertEqual(MacTweaksDock.clear(env), .cleared(5), "Clear on a settled Dock")
        assertTrue(fx.dockIDs.isEmpty && dock.kills == 1 && dock.clobbers == 0, "...one restart, the new Dock empty")
        assertTrue(fx.clock.timeIntervalSince(dock.started) >= MacTweaksDock.checkAge, "...checked once the new Dock has run a moment")

        // QA's Restore 4 s after Clear: the Dock killed while it starts writes its icons back. Here
        // Restore waits until the Dock has run settleAge, so it isn't killed in that window.
        dock.writesWhenKilled = 3.5...4.5
        fx.clock = dock.started.addingTimeInterval(4)
        assertEqual(MacTweaksDock.restore(env), .restored(5), "Restore right after Clear")
        assertTrue(dock.agesAtKill.last.map { $0 >= MacTweaksDock.settleAge } == true && dock.clobbers == 0,
                   "...waits until the Dock that just restarted has run \(MacTweaksDock.settleAge) s before writing: \(dock.agesAtKill)")
        assertTrue(exact() && !FileManager.default.fileExists(atPath: env.backupURL.path), "...the icons back exactly, then the backup goes")

        // Clear then Restore at once, each waiting its turn.
        assertEqual(MacTweaksDock.clear(env), .cleared(5), "Clear again")
        assertEqual(MacTweaksDock.restore(env), .restored(5), "...and Restore at once")
        assertTrue(exact() && dock.clobbers == 0 && dock.agesAtKill.allSatisfy { $0 >= MacTweaksDock.settleAge }, "...never killing a Dock that is starting")

        // A restart that loses the change once: the Dock comes back with its old icons, Restore
        // writes them again and checks again; the backup stays until the second check.
        dock.writesWhenKilled = nil
        assertEqual(MacTweaksDock.clear(env), .cleared(5), "Cleared for the lost restart")
        dock.clobberNext = 1
        dock.backupAtKill = []
        let kills = dock.kills
        assertEqual(MacTweaksDock.restore(env), .restored(5), "A Restore whose first restart was lost tries once more")
        assertTrue(dock.kills == kills + 2 && dock.backupAtKill == [true, true] && exact() && !FileManager.default.fileExists(atPath: env.backupURL.path),
                   "...two restarts, the backup there through both, gone once the icons check out: \(dock.backupAtKill)")

        // Lost twice: Restore says so and keeps the backup.
        assertEqual(MacTweaksDock.clear(env), .cleared(5), "Cleared for the twice-lost restart")
        dock.clobberNext = 2
        assertEqual(MacTweaksDock.restore(env), .overwritten, "A Restore lost twice says so")
        assertTrue(fx.dockIDs.isEmpty && FileManager.default.fileExists(atPath: env.backupURL.path), "...the backup kept for the next one")
        assertTrue(MacTweaksDock.problem(.overwritten, for: .restore)?.contains("The backup is kept") == true, "...and the row says so")
        assertEqual(MacTweaksDock.restore(env), .restored(5), "The next Restore puts them back")
        assertTrue(exact(), "...exactly")

        // Clear lost twice: the icons stay and so does the backup.
        dock.clobberNext = 2
        assertEqual(MacTweaksDock.clear(env), .overwritten, "A Clear the Dock lost twice says so")
        assertTrue(exact() && FileManager.default.fileExists(atPath: env.backupURL.path), "...the icons stay, the backup with them")
        assertEqual(MacTweaksDock.restore(env), .restored(0), "Restore then finds every icon there: nothing written, the backup gone")
        assertTrue(!FileManager.default.fileExists(atPath: env.backupURL.path), "...gone")

        // No Dock comes back after the restart: Restore can't check, so the backup stays.
        assertEqual(MacTweaksDock.clear(env), .cleared(5), "Cleared for the Dock that doesn't come back")
        dock.comesBack = false
        let before = fx.clock
        assertEqual(MacTweaksDock.restore(env), .noDock, "No Dock after the restart: Restore can't check it")
        assertTrue(FileManager.default.fileExists(atPath: env.backupURL.path), "...and keeps the backup")
        assertTrue(fx.clock.timeIntervalSince(before) <= MacTweaksDock.settleAge + MacTweaksDock.upTimeout + 2,
                   "...after bounded waits: \(fx.clock.timeIntervalSince(before)) s")
        assertTrue(MacTweaksDock.problem(.noDock, for: .restore)?.contains("The backup is kept") == true, "...as the row says")
        // No Dock before the write: nothing is written or restarted.
        fx.setDock([])
        let killsBefore = dock.kills
        let icons = fx.value("com.apple.dock", "persistent-apps")
        assertEqual(MacTweaksDock.restore(env), .noDock, "No Dock running: Restore writes nothing")
        assertTrue(dock.kills == killsBefore && fx.value("com.apple.dock", "persistent-apps") == icons, "...and restarts nothing")
        dock.comesBack = true
        dock.kill()
        dock.started = fx.clock.addingTimeInterval(-600)
        assertEqual(MacTweaksDock.restore(env), .restored(5), "With a Dock again, the backup puts everything back")

        // Settings' Dock-removal tweak and its undo: checked in the Dock its restart brings up.
        testSettingsDockRestartChecked()
        print("✅ The Dock's restart, checked passed!\n")
    }

    static func testSettingsDockRestartChecked() {
        let apps: [(String?, String)] = [("com.apple.finder.notes", "Notes"), ("com.apple.Music", "Music"), (nil, "spacer"),
                                         ("com.apple.TV", "TV"), ("com.example.editor", "Editor")]
        let key = "dock:" + MacTweaksSettings.unusedDockApps.joined(separator: ",")
        func setUp(_ name: String) -> (SettingsFixture, FakeDock, MacTweaksProvider.Environment) {
            let fx = SettingsFixture(name)
            fx.setDock(apps)
            let dock = FakeDock(fx)
            dock.started = fx.clock.addingTimeInterval(-600)
            var env = fx.environment
            let record = env.settings.restart
            env.settings.restart = { name in
                let ok = record(name)
                if name == "Dock" { dock.kill() }
                return ok
            }
            env.settings.runningDock = { dock.running }
            env.settings.pause = { dock.pause($0) }
            return (fx, dock, env)
        }
        func apply(_ fx: SettingsFixture, _ env: MacTweaksProvider.Environment, _ id: String) -> MacTweaksSettings.ApplyResult {
            MacTweaksSettings.apply(MacTweaksSettings.rows(MacTweaksSettings.read(env)).filter { $0.id == id }, env: env)
        }

        // A Dock that just restarted settles first: the removal's restart never kills it starting.
        var (fx, dock, env) = setUp("dock-settle")
        dock.started = fx.clock.addingTimeInterval(-1)
        dock.writesWhenKilled = 0...7
        final class Lines: @unchecked Sendable { var all: [String] = [] }
        let lines = Lines()
        var result = MacTweaksSettings.apply(MacTweaksSettings.rows(MacTweaksSettings.read(env)).filter { $0.id == "dock-apple-apps" }, env: env,
                                             progress: { lines.all.append($0) })
        assertTrue(dock.clobbers == 0 && fx.dockIDs == ["com.apple.finder.notes", nil, "com.example.editor"] && result.receipt.problems.isEmpty,
                   "The removal waits for a Dock that just restarted: \(dock.agesAtKill) \(result.receipt.problems)")
        assertTrue(lines.all.contains("Waiting for the Dock to finish starting…"), "...and says so while it waits: \(lines.all)")

        // The restart loses the removal once: removed again, restarted again, journaled once.
        (fx, dock, env) = setUp("dock-lost-once")
        dock.clobberNext = 1
        result = apply(fx, env, "dock-apple-apps")
        assertTrue(fx.dockIDs == ["com.apple.finder.notes", nil, "com.example.editor"] && fx.killed == ["Dock", "Dock"]
                   && fx.journal.entry(key)?.tiles?.map(\.index) == [1, 3] && result.receipt.problems.isEmpty
                   && result.receipt.lines.first == "Applied: Remove unused Apple apps from the Dock.",
                   "A removal its restart lost is made again and checked again: \(fx.killed) \(result.receipt.problems)")

        // Lost twice: the apps are back, so the journal entry goes, and the receipt says so.
        (fx, dock, env) = setUp("dock-lost-twice")
        dock.clobberNext = 2
        result = apply(fx, env, "dock-apple-apps")
        assertEqual(fx.dockIDs, apps.map(\.0), "Lost twice: the Dock keeps its icons")
        assertTrue(fx.journal.entry(key) == nil && result.receipt.headline == "Nothing changed." && !result.receipt.isSuccess
                   && result.receipt.problems.contains { $0.contains("restarted with these icons still in it, twice") }
                   && !result.receipt.lines.contains { $0.hasPrefix("Applied:") },
                   "...nothing journaled for a change the Dock didn't keep, and the receipt says why: \(result.receipt.headline) \(result.receipt.problems) \(result.receipt.lines)")

        // A removal that sticks, then its undo lost twice: the record stays, so undoing again retries.
        (fx, dock, env) = setUp("dock-undo-lost")
        _ = apply(fx, env, "dock-apple-apps")
        let entry = fx.journal.json(key)
        assertTrue(entry != nil && fx.dockIDs == ["com.apple.finder.notes", nil, "com.example.editor"], "Removed and journaled")
        dock.clobberNext = 2
        result = apply(fx, env, "dock-apple-apps")
        assertTrue(fx.dockIDs == ["com.apple.finder.notes", nil, "com.example.editor"] && fx.journal.json(key) == entry
                   && result.receipt.problems.contains { $0.contains("undoing again retries") } && !result.receipt.lines.contains { $0.hasPrefix("Undone:") },
                   "An undo its restart lost twice keeps the journal entry as it was: \(result.receipt.problems)")
        result = apply(fx, env, "dock-apple-apps")
        assertTrue(fx.dockIDs == apps.map(\.0) && fx.journal.json(key) == nil && result.receipt.lines.first == "Undone: Remove unused Apple apps from the Dock.",
                   "...and the next undo puts them back: \(result.receipt.lines) \(result.receipt.problems)")

        // Undo everything, its Dock restart lost twice: that entry is kept and said.
        (fx, dock, env) = setUp("dock-undo-everything")
        _ = apply(fx, env, "dock-apple-apps")
        dock.clobberNext = 2
        result = apply(fx, env, MacTweaksSettings.undoEverythingID)
        assertTrue(fx.journal.json(key) != nil && result.receipt.headline == "Nothing changed." && !result.receipt.isSuccess
                   && result.receipt.problems.contains { $0.contains("restarted without the icons put back") },
                   "Undo everything keeps a Dock entry its restart lost: \(result.receipt.headline) \(result.receipt.problems)")
        dock.clobberNext = 1
        result = apply(fx, env, MacTweaksSettings.undoEverythingID)
        assertTrue(fx.journal.isEmpty && fx.dockIDs == apps.map(\.0) && result.receipt.headline == "Everything Lightspot changed is back.",
                   "...and puts it back once the Dock keeps it, retrying a lost restart: \(result.receipt.headline) \(result.receipt.problems)")
    }

    // MARK: The profile

    static func testSettingsProfile() {
        print("Testing Settings in the profile...")
        do {
            let contents = MacTweaksProfile.Contents(ai: nil, tweaks: ["analytics", "improve-siri", "safari-suggestions", "future-tweak"])
            let data = try MacTweaksProfile.data(contents)
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as! [String: Any]
            let payloads = plist["PayloadContent"] as! [[String: Any]]
            func forced(_ domain: String) -> [String: Any]? {
                let payload = payloads.first { ($0["PayloadIdentifier"] as? String)?.hasSuffix(".preferences." + domain) == true }
                return ((payload?["PayloadContent"] as? [String: Any])?[domain] as? [String: Any])
                    .flatMap { ($0["Forced"] as? [[String: Any]])?.first?["mcx_preference_settings"] as? [String: Any] }
            }
            let restrictions = payloads.first { $0["PayloadType"] as? String == "com.apple.applicationaccess" }
            assertTrue(restrictions?["allowDiagnosticSubmission"] as? Bool == false && restrictions?["allowWritingTools"] == nil,
                       "A tweak-only profile restricts the tweak and leaves Apple Intelligence alone")
            assertEqual(forced("com.apple.assistant.support")?["Siri Data Sharing Opt-In Status"] as? Int, 2, "Forced tweak keys are in their domain's payload")
            assertTrue(forced("com.apple.Safari")?["UniversalSearchEnabled"] as? Bool == false && forced("com.apple.Safari")?["SuppressSearchSuggestions"] as? Bool == true,
                       "...both of Safari's")
            assertTrue(forced("com.apple.MobileAsset") == nil, "No model download is blocked")
            let marker = forced(MacTweaksProfile.identifier)
            assertTrue(marker?["ai"] as? Bool == false && marker?["tweaks"] as? String == "analytics,improve-siri,safari-suggestions",
                       "The marker records the tweaks it holds, an unknown one dropped")
            assertTrue((plist["PayloadDescription"] as? String)?.hasPrefix("Locks the settings chosen") == true, "Its description says what it locks")
            let merged = try PropertyListSerialization.propertyList(from: MacTweaksProfile.data(.init(ai: [], tweaks: ["improve-siri"])), format: nil) as! [String: Any]
            let mergedPayloads = merged["PayloadContent"] as! [[String: Any]]
            let assistant = mergedPayloads.first { ($0["PayloadIdentifier"] as? String)?.hasSuffix(".preferences.com.apple.assistant.support") == true }
            let assistantKeys = ((assistant?["PayloadContent"] as? [String: Any])?["com.apple.assistant.support"] as? [String: Any])
                .flatMap { ($0["Forced"] as? [[String: Any]])?.first?["mcx_preference_settings"] as? [String: Any] }
            assertTrue(assistantKeys?["Assistant Enabled"] as? Bool == false && assistantKeys?["Siri Data Sharing Opt-In Status"] as? Int == 2,
                       "Apple Intelligence's and a tweak's keys share one payload per domain")
            let temp = NSTemporaryDirectory() + "lightspot-settings-profile-\(getpid()).mobileconfig"
            try data.write(to: URL(fileURLWithPath: temp))
            assertEqual(CleanDevMacEngine.run("/usr/bin/plutil", ["-lint", temp], timeout: 10).status, 0, "The profile is well-formed (plutil -lint)")
            try? FileManager.default.removeItem(atPath: temp)
        } catch { assertTrue(false, "the tweak profile builds: \(error)") }
        // A target without Apple Intelligence never matches a stale profile that still turns it off.
        let all = Set(Catalog.availableFeatures.map(\.id))
        let stale = MacTweaksProfile.Installed(on: true, ai: true, kept: [], tweaks: ["analytics"], features: all.subtracting(["siri"]))
        assertTrue(!MacTweaksProfile.matches(.init(ai: nil, tweaks: ["analytics"]), installed: stale), "A stale profile is no match for a target without Apple Intelligence")

        // The flow: local changes first, then the restarts, then the profile; Apple Intelligence kept.
        let fx = SettingsFixture("profile")
        fx.installProfile(.init(ai: ["siri"], tweaks: []))
        var result = fx.apply(["file-extensions", "analytics"])
        assertEqual(fx.presented, [MacTweaksProfile.Contents(ai: ["siri"], tweaks: ["analytics"])], "The profile gains the tweak and keeps Apple Intelligence")
        let firstWrite = fx.events.firstIndex { $0.hasPrefix("write:") } ?? .max
        let restart = fx.events.firstIndex(of: "killall Finder") ?? .max
        let present = fx.events.firstIndex(of: "present") ?? .max
        assertTrue(firstWrite < restart && restart < present, "Local changes, then the restart, then the profile: \(fx.events)")
        assertTrue(result.receipt.isSuccess && result.receipt.lines.contains("Locked by Lightspot's profile: Turn off Mac Analytics."), "The receipt says what the profile locks")
        // Only a change of its tweaks touches the profile.
        fx.presented = []
        result = fx.apply(["hidden-files"])
        assertTrue(fx.presented.isEmpty && fx.adminScripts.isEmpty, "A local tweak alone leaves the profile")
        // The wait cancelled: local changes stay, the receipt says the profile waits.
        let wait = SettingsFixture("profile-wait")
        wait.approveOnPresent = false
        var env = wait.environment
        env.intelligence.sleep = { [wait] _ in wait.sleepCount += 1; wait.clock = wait.clock.addingTimeInterval(1); if wait.sleepCount == 3 { wait.cancelled = true } }
        result = MacTweaksSettings.apply(wait.rows.filter { ["status-bar", "game-center"].contains($0.id) }, env: env)
        assertTrue(result.receipt.headline.hasSuffix("The profile is waiting for you.") && !result.receipt.isSuccess
                   && wait.value("com.apple.finder", "ShowStatusBar") == .bool(true), "A stopped wait keeps the local change and says the profile waits")
        // Removal: the last tweak out, the administrator batch, judged by the marker.
        let removal = SettingsFixture("profile-removal")
        removal.installProfile(.init(ai: nil, tweaks: ["analytics"]))
        result = removal.apply(["analytics"])
        assertTrue(removal.adminScripts.count == 1 && removal.adminScripts[0].contains("'/usr/bin/profiles' remove -identifier 'com.lightspot.app.tweaks' -forced")
                   && !removal.installed.on && result.receipt.isSuccess, "Taking out the last tweak removes the profile in one batch")
        let cancelled = SettingsFixture("profile-cancel")
        cancelled.installProfile(.init(ai: nil, tweaks: ["analytics"]))
        cancelled.adminAnswer = .cancelled
        result = cancelled.apply(["analytics"])
        assertTrue(cancelled.installed.on && cancelled.deviceManagementOpened == 0 && !result.receipt.isSuccess
                   && result.receipt.problems.contains { $0.contains("prompt was cancelled") }, "A cancelled prompt stops there and says so")
        // A tweak another profile took over since the scan is left alone at apply time.
        let managed = SettingsFixture("profile-managed")
        let shown = managed.rows.filter { $0.id == "path-bar" }
        managed.force("com.apple.finder", "ShowPathbar", .bool(false))
        result = MacTweaksSettings.apply(shown, env: managed.environment)
        assertTrue(managed.writes.isEmpty && result.receipt.notes.contains { $0.contains("another configuration profile") },
                   "A tweak managed since the scan is never written")
        // The Recommended preset's receipt: one line per kind, so the overlay shows all of it.
        let preset = SettingsFixture("profile-preset")
        let presetRows = preset.rows
        let presetTicks = Set(presetRows.first { $0.id == "preset-recommended" }?.ticks ?? [])
        result = MacTweaksSettings.apply(presetRows.filter { presetTicks.contains($0.id) }, env: preset.environment)
        assertTrue(result.receipt.headline == "Changed 12 settings." && result.receipt.lines.count == 3 && result.receipt.lines[0].hasPrefix("Applied: Stop clicks")
                   && result.receipt.lines[2].hasPrefix("Locked by Lightspot's profile: Turn off Mac Analytics, "),
                   "Applied, the restarts, then what the profile locks: \(result.receipt.headline) \(result.receipt.lines)")
        // Settings' scan removes the profile file once the profile is installed, on a Mac without
        // the Apple Intelligence section too.
        let file = SettingsFixture("profile-file")
        _ = MacTweaksSettings.Engine(environment: file.environment).scan(only: nil, progress: nil)
        assertEqual(file.profileFileRemovals, 0, "Without the profile, a scan leaves its file")
        file.installProfile(.init(ai: nil, tweaks: ["analytics"]))
        _ = MacTweaksSettings.Engine(environment: file.environment).scan(only: nil, progress: nil)
        assertEqual(file.profileFileRemovals, 1, "Once it is installed, Settings' scan removes it")
        // A marker ID this version doesn't know (after a downgrade): a plan that changes the
        // profile says it drops it, one that leaves the profile says nothing.
        let downgrade = SettingsFixture("profile-downgrade")
        downgrade.installProfile(.init(ai: nil, tweaks: ["analytics"]))
        downgrade.installed.tweaks.insert("future-tweak")
        let dropped = MacTweaksSettings.droppedNote(["future-tweak"])!
        let rebuild = MacTweaksSettings.plan(downgrade.rows.filter { $0.id == "improve-siri" }, downgrade.reading)
        assertTrue(rebuild.profile?.tweaks == ["analytics", "improve-siri"] && rebuild.dropped == ["future-tweak"]
                   && MacTweaksSettings.planNotes(ticked: downgrade.rows.filter { $0.id == "improve-siri" }, context: downgrade.reading).contains(dropped),
                   "A rebuilt profile drops the unknown ID, and the plan says so")
        assertTrue(MacTweaksSettings.plan(downgrade.rows.filter { $0.id == "file-extensions" }, downgrade.reading).dropped.isEmpty
                   && !MacTweaksSettings.planNotes(ticked: downgrade.rows.filter { $0.id == "file-extensions" }, context: downgrade.reading).contains(dropped),
                   "A plan that leaves the profile keeps it, and says nothing")
        result = MacTweaksSettings.apply(downgrade.rows.filter { $0.id == "improve-siri" }, env: downgrade.environment)
        assertTrue(result.receipt.lines.contains("Taken out of Lightspot's profile: future-tweak."), "...and the receipt names it: \(result.receipt.lines)")
        // Apple Intelligence's turn-off rebuilds the profile from the tweaks this version knows, so
        // the unknown ID can't keep the wait from ever matching.
        let ai = AIFixture()
        ai.inventory = spatialRetiredInventory
        let before = MacTweaksProfile.Installed(on: true, ai: false, kept: [], tweaks: ["analytics", "future-tweak"], features: AIFixture.allIDs)
        ai.installed = before
        ai.onSleep = { [unowned ai] count in
            // macOS installs it; its marker records only the tweaks the profile could build.
            guard count == 1, let contents = ai.presented.first else { return }
            ai.installed = MacTweaksProfile.Installed(on: true, ai: contents.ai != nil, kept: contents.ai ?? [],
                                                      tweaks: MacTweaksSettings.profileTweakIDs(contents.tweaks), features: AIFixture.allIDs)
        }
        let aiRows = featureRows(ai)
        assertTrue(MacTweaksIntelligence.planNotes(ticked: aiRows, shown: aiRows, context: .init(inventory: ai.inventory, installed: before)).contains(dropped),
                   "Apple Intelligence's plan says the unknown ID goes too")
        let aiResult = MacTweaksIntelligence.apply(aiRows, shown: aiRows, env: ai.environment)
        assertTrue(ai.presented.first?.tweaks == ["analytics"] && aiResult.receipt.isSuccess && ai.installed.tweaks == ["analytics"],
                   "Turning Apple Intelligence off with an unknown ID in the marker works: \(aiResult.receipt.headline)")
        print("✅ Settings in the profile passed!\n")
    }

    // MARK: Undo everything

    static func testSettingsUndoEverything() {
        print("Testing Undo everything...")
        let fx = SettingsFixture("undo-all")
        // What Lightspot changed earlier, and the journal that says so; one entry from a tweak no
        // longer in the catalog, one of a kind this version doesn't know, one background item.
        fx.set("com.apple.finder", "AppleShowAllFiles", .bool(true))
        fx.set("com.apple.dock", "show-recents", .bool(false))
        fx.set("com.example.retired", "OldKey", .bool(true))
        fx.disabled = ["com.apple.rcd"]
        fx.setDock([("com.example.editor", "Editor")])
        _ = MacTweaksSettings.Environment.live.setHidden(fx.home + "/Library", false)
        var journal = MacTweaksJournal()
        let date = fx.clock
        journal.recordIfAbsent("pref:com.apple.finder:AppleShowAllFiles", .pref(tweak: "hidden-files", date: date, domain: "com.apple.finder",
                                                                              key: "AppleShowAllFiles", previous: nil, restart: ["Finder"]))
        journal.recordIfAbsent("pref:com.apple.dock:show-recents", .pref(tweak: "dock-recents", date: date, domain: "com.apple.dock",
                                                                       key: "show-recents", previous: .int(1), restart: ["Dock"]))
        journal.recordIfAbsent("pref:com.example.retired:OldKey", .pref(tweak: "retired-tweak", date: date, domain: "com.example.retired",
                                                                      key: "OldKey", previous: .bool(false), restart: ["Finder"]))
        journal.recordIfAbsent("service:com.apple.rcd", .service(tweak: "media-keys", date: date, label: "com.apple.rcd", wasDisabled: false,
                                                                 plist: "/System/Library/LaunchAgents/com.apple.rcd.plist"))
        let music = MacTweaksDock.encode(SettingsFixture.tile("com.apple.Music", "Music"))!
        journal.recordIfAbsent("dock:" + MacTweaksSettings.unusedDockApps.joined(separator: ","),
                               .dock(tweak: "dock-apple-apps", date: date, tiles: [.init(index: 0, label: "Music", plist: music)], restart: ["Dock"]))
        journal.recordIfAbsent("library", .hidden(tweak: "show-library", date: date, path: "Library", wasHidden: true))
        journal.recordIfAbsent("firmware:x", Data(#"{"kind":"firmware","tweak":"future"}"#.utf8))
        journal.recordIfAbsent("background:system/us.zoom.ZoomDaemon", Data(#"{"kind":"background","label":"us.zoom.ZoomDaemon","tweak":"background:system/us.zoom.ZoomDaemon"}"#.utf8))
        try? journal.saveAhead(url: fx.journalURL)
        fx.installProfile(.init(ai: [], tweaks: ["analytics"]))

        let row = fx.row(MacTweaksSettings.undoEverythingID)
        assertTrue(row?.exclusive == true && row?.undoes == true && row?.countLabel == "9 changes", "Undo everything counts every entry and the profile")
        let lines = row?.items.map(\.target) ?? []
        assertTrue(lines.first?.hasPrefix("Lightspot's profile: '/usr/bin/profiles' remove") == true && lines.first?.contains("Apple Intelligence comes back on") == true,
                   "The plan lists the profile first, with what comes back")
        assertTrue(lines.contains("defaults delete com.example.retired OldKey") == false && lines.contains("defaults write com.example.retired OldKey -bool false"),
                   "An entry from a tweak no longer in the catalog is listed from its own fields")
        assertTrue(lines.contains { $0.hasPrefix("firmware:x: kept") } && lines.contains { $0.hasPrefix("background:system/us.zoom.ZoomDaemon: kept") },
                   "Unknown kinds and, without the hook, background items are kept")
        let notes = MacTweaksSettings.planNotes(ticked: [row!], context: fx.reading)
        assertTrue(notes.contains(MacTweaksSettings.trashNote) && notes.contains(MacTweaksSettings.sharedProfileNote), "The plan says the Trash stays and the profile is shared")

        // The background hook: its root steps join the one batch; verified entries go.
        final class Calls: @unchecked Sendable { var user = 0; var keys: [String] = [] }
        let calls = Calls()
        fx.background = { entries in
            calls.keys = entries.map(\.key)
            return MacTweaksSettings.BackgroundUndo(adminCommands: ["/bin/launchctl enable 'system/us.zoom.ZoomDaemon'"],
                                                    adminKeys: ["background:system/us.zoom.ZoomDaemon"],
                                                    userSteps: { calls.user += 1; return [] }, outcome: { _, _ in .undone(line: nil) })
        }
        let result = MacTweaksSettings.apply([row!], env: fx.environment)
        assertEqual(fx.value("com.apple.finder", "AppleShowAllFiles"), nil, "A key that was unset is deleted")
        assertEqual(fx.value("com.apple.dock", "show-recents"), .int(1), "A recorded value comes back as it was")
        assertEqual(fx.value("com.example.retired", "OldKey"), .bool(false), "An entry for a tweak no longer in the catalog is undone too")
        assertTrue(!fx.disabled.contains("com.apple.rcd") && fx.loaded.contains("com.apple.rcd"), "rcd is enabled and bootstrapped again")
        assertEqual(fx.dockIDs, ["com.apple.Music", "com.example.editor"], "The Dock tile goes back to its place")
        assertEqual(MacTweaksSettings.Environment.live.isHidden(fx.home + "/Library"), true, "~/Library is hidden again")
        assertEqual(fx.killed, ["Finder", "Dock"], "Finder and the Dock restart once each")
        assertEqual(fx.adminScripts.count, 1, "One administrator prompt for everything")
        assertTrue(fx.adminScripts[0].contains("'/usr/bin/profiles' remove") && fx.adminScripts[0].contains("/bin/launchctl enable 'system/us.zoom.ZoomDaemon'"),
                   "...holding the profile's removal and Background Items' root steps")
        assertTrue(calls.keys == ["background:system/us.zoom.ZoomDaemon"] && calls.user == 1, "The hook gets the background entries as (key, json), and runs its user steps")
        assertTrue(!fx.installed.on, "The profile is removed")
        assertEqual(fx.journal.keys, ["firmware:x"], "Every entry is gone but the kind this version can't undo")
        assertTrue(!result.receipt.isSuccess && result.receipt.headline == "Some changes couldn't be undone.", "...so the receipt isn't a full success")
        // A blocked journal: nothing at all.
        let blocked = SettingsFixture("undo-all-blocked")
        try? Data("garbage".utf8).write(to: blocked.journalURL)
        var fs = MacTweaksJournal.FileSystem.live
        fs.move = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        fs.canRename = { _ in false }
        blocked.fileSystem = fs
        blocked.installed = MacTweaksProfile.Installed(on: true, ai: false, tweaks: ["analytics"])
        let undoRow = MacTweaksRow(id: MacTweaksSettings.undoEverythingID, symbol: "x", title: "x", detail: "")
        let none = MacTweaksSettings.apply([undoRow.with(exclusive: true)], env: blocked.environment)
        assertTrue(none.receipt.headline == "Nothing changed." && blocked.adminScripts.isEmpty && blocked.installed.on, "A blocked journal changes nothing, the profile included")

        // Without the profile, Background Items' root steps still run, in one batch.
        let zoom = #"{"kind":"background","label":"us.zoom.ZoomDaemon","tweak":"background:system/us.zoom.ZoomDaemon"}"#
        let zoomKey = "background:system/us.zoom.ZoomDaemon"
        let enableZoom = "/bin/launchctl enable 'system/us.zoom.ZoomDaemon'"
        var backgroundOnly = MacTweaksJournal()
        backgroundOnly.recordIfAbsent("background:system/us.zoom.ZoomDaemon", Data(zoom.utf8))
        let noProfile = SettingsFixture("undo-all-no-profile")
        try? backgroundOnly.saveAhead(url: noProfile.journalURL)
        noProfile.background = { _ in
            MacTweaksSettings.BackgroundUndo(adminCommands: [enableZoom], adminKeys: [zoomKey], outcome: { _, _ in .undone(line: nil) })
        }
        var undoAll = MacTweaksSettings.apply(noProfile.rows.filter { $0.id == MacTweaksSettings.undoEverythingID }, env: noProfile.environment)
        assertTrue(noProfile.adminScripts.count == 1 && noProfile.adminScripts[0].contains(enableZoom) && !noProfile.adminScripts[0].contains("profiles"),
                   "Without the profile, the background items' root steps run in one batch")
        assertTrue(undoAll.receipt.isSuccess && noProfile.journal.isEmpty, "...and their entry goes once verified: \(undoAll.receipt.problems)")
        // The profile removed between the reading and the batch: the root steps still run, once.
        let gone = SettingsFixture("undo-all-profile-gone")
        try? backgroundOnly.saveAhead(url: gone.journalURL)
        gone.installProfile(.init(ai: nil, tweaks: ["analytics"]))
        gone.background = { [unowned gone] _ in
            gone.removeProfile()
            return MacTweaksSettings.BackgroundUndo(adminCommands: [enableZoom], adminKeys: [zoomKey], outcome: { _, _ in .undone(line: nil) })
        }
        undoAll = MacTweaksSettings.apply(gone.rows.filter { $0.id == MacTweaksSettings.undoEverythingID }, env: gone.environment)
        assertTrue(gone.adminScripts.count == 1 && gone.adminScripts[0].contains(enableZoom) && !gone.adminScripts[0].contains("profiles"),
                   "A profile gone before the batch still leaves the root steps to run: \(gone.adminScripts.count) batches")
        assertTrue(undoAll.receipt.isSuccess && gone.journal.isEmpty, "...and Undo everything finishes: \(undoAll.receipt.problems)")
        // A prompt cancelled with no profile says what stays: the background items, not a profile.
        let cancelledBatch = SettingsFixture("undo-all-batch-cancelled")
        try? backgroundOnly.saveAhead(url: cancelledBatch.journalURL)
        cancelledBatch.adminAnswer = .cancelled
        cancelledBatch.background = { _ in
            MacTweaksSettings.BackgroundUndo(adminCommands: [enableZoom], adminKeys: [zoomKey], outcome: { _, _ in .kept(problem: nil) })
        }
        undoAll = MacTweaksSettings.apply(cancelledBatch.rows.filter { $0.id == MacTweaksSettings.undoEverythingID }, env: cancelledBatch.environment)
        assertEqual(undoAll.receipt.problems, ["The administrator prompt was cancelled, so background items for every account stay off."],
                    "A cancelled prompt without the profile names only what stays")
        // An entry of a kind this version reads that doesn't decode: kept, and the plan and the
        // receipt say why.
        let damaged = SettingsFixture("undo-all-damaged")
        var damagedJournal = MacTweaksJournal()
        damagedJournal.recordIfAbsent("pref:com.example:Key", Data(#"{"date":"not a date","kind":"pref","tweak":"x"}"#.utf8))
        try? damagedJournal.saveAhead(url: damaged.journalURL)
        let damagedRow = damaged.row(MacTweaksSettings.undoEverythingID)
        assertEqual(damagedRow?.items.map(\.target), ["pref:com.example:Key: kept, its journal entry can't be read, so Lightspot can't tell what to put back"],
                    "The plan says a damaged entry is kept, and why")
        undoAll = MacTweaksSettings.apply([damagedRow!], env: damaged.environment)
        assertTrue(!undoAll.receipt.isSuccess && undoAll.receipt.notes.contains { $0.hasPrefix("Kept: 1 change whose journal entry can't be read") }
                   && damaged.journal.json("pref:com.example:Key") != nil, "...and so does the receipt, keeping it: \(undoAll.receipt.notes)")
        print("✅ Undo everything passed!\n")
    }

    // MARK: Ticks, the provider and the search row

    static func testSettingsTicksAndProvider() {
        print("Testing Settings' ticks, provider and search row...")
        let fx = SettingsFixture("ticks")
        fx.set("com.apple.finder", "ShowPathbar", .bool(true))
        let rows = fx.rows
        assertEqual(Array(rows.prefix(2).map(\.id)), ["preset-recommended", "preset-maximum-privacy"], "The presets come first")
        assertTrue(fx.row(MacTweaksSettings.undoEverythingID) == nil, "With nothing to undo there is no Undo everything row")
        assertTrue(rows.filter { MacTweaksSettings.tweak($0.id) != nil }.allSatisfy { $0.group != nil && !$0.isDefault }, "Every tweak has its group, none starts ticked")
        assertTrue(rows.filter { $0.tags.contains(MacTweaksSettings.profileTag) }.map(\.id) == MacTweaksSettings.catalog.filter(\.inProfile).map(\.id),
                   "Profile rows carry the Profile tag")
        let recommended = rows.first { $0.id == "preset-recommended" }!
        assertTrue(recommended.ticks?.contains("path-bar") == false && recommended.ticks?.contains("analytics") == true, "A preset ticks only what isn't on yet")
        var ticks = MacTweaksTicks.toggled([], recommended.id, in: rows)
        assertEqual(ticks, Set(recommended.ticks ?? []), "Space on a preset ticks its rows")
        assertEqual(MacTweaksTicks.box(recommended, ticks, in: rows), .ticked, "...and its box shows them all ticked")
        ticks = MacTweaksTicks.toggled(ticks, "analytics", in: rows)
        assertEqual(MacTweaksTicks.box(recommended, ticks, in: rows), .mixed, "Some of them: mixed")
        ticks = MacTweaksTicks.toggled(MacTweaksTicks.toggled(ticks, "analytics", in: rows), recommended.id, in: rows)
        assertTrue(ticks.isEmpty, "Space again unticks them")
        let maximum = rows.first { $0.id == "preset-maximum-privacy" }!
        ticks = MacTweaksTicks.toggled([], maximum.id, in: rows)
        assertTrue(Set(recommended.ticks ?? []).isSubset(of: ticks) && ticks.contains("game-center"), "Maximum privacy ticks Recommended's and its own")
        assertTrue(MacTweaksTicks.ticked(rows, ticks.union([recommended.id])).allSatisfy { !$0.isPreset }, "A preset is never applied")
        assertEqual(MacTweaksTicks.box(rows.first { $0.id == "path-bar" }!, ["path-bar"], in: rows), .undo, "An On row's tick is drawn as an undo")
        // Undo everything is exclusive.
        let undo = MacTweaksRow(id: MacTweaksSettings.undoEverythingID, symbol: "x", title: "x", detail: "").with(exclusive: true)
        let withUndo = rows + [undo]
        assertEqual(MacTweaksTicks.toggled(["analytics"], undo.id, in: withUndo), [undo.id], "Ticking Undo everything clears the other ticks")
        assertEqual(MacTweaksTicks.toggled([undo.id], maximum.id, in: withUndo).contains(undo.id), false, "...and a preset clears it")

        // The provider: built, scanned, applied with a full rescan, the sibling's scan dropped.
        assertTrue(MacTweaksSection.built.contains(.settings), "Settings is built on every Mac")
        assertEqual(MacTweaksSection.sections(appleIntelligence: false), [.freeUpSpace, .settings, .backgroundItems], "...Apple Intelligence or not")
        let provider = MacTweaksProvider(environment: fx.environment)
        func wait(_ section: MacTweaksSection, _ done: (MacTweaksProvider.SectionState) -> Bool) -> MacTweaksProvider.SectionState {
            let deadline = Date().addingTimeInterval(20)
            while Date() < deadline {
                let state = provider.snapshot[section]
                if done(state) { return state }
                usleep(5_000)
            }
            print("❌ FAIL: \(section) never got there; at \(provider.snapshot[section].phase)")
            exit(1)
        }
        provider.open(.settings)
        let ready = wait(.settings) { $0.phase == .ready }
        assertTrue(provider.snapshot.settingsScan != nil && ready.rows.count >= 43, "Opening scans and keeps what it read for the plan")
        assertTrue(!provider.planNotes(.settings, rows: ready.rows.filter { $0.id == "file-extensions" }).isEmpty, "The plan's notes come from that scan")
        if MacTweaksSection.built.contains(.appleIntelligence) {
            provider.open(.appleIntelligence)
            _ = wait(.appleIntelligence) { $0.phase == .ready }
        }
        provider.apply(.settings, ids: ["file-extensions", "preset-recommended"])
        let done = wait(.settings) { $0.phase == .finished }
        assertTrue(done.receipt?.headline == "Changed 1 setting." && done.rows.first { $0.id == "file-extensions" }?.countLabel == "On",
                   "A preset ID is never applied; the receipt and the full rescan show the change")
        assertEqual(done.rows.count, ready.rows.count + (ready.rows.contains { $0.id == MacTweaksSettings.undoEverythingID } ? 0 : 1),
                    "Every row comes back, Undo everything now among them")
        assertEqual(done.rows.last?.id, MacTweaksSettings.undoEverythingID, "...as the last row")
        if MacTweaksSection.built.contains(.appleIntelligence) {
            assertTrue(provider.snapshot[.appleIntelligence].scannedAt == nil, "Apple Intelligence's scan no longer stands: they share the profile")
        }
        fx.clock = fx.clock.addingTimeInterval(6 * 60)
        provider.overlayClosed()
        assertTrue(provider.snapshot[.settings].rows.isEmpty && provider.snapshot.settingsScan == nil,
                   "Closing drops an old receipt's rows and what the scan read")
        // The search row: high-intent phrases open the section; bare words stay with their rows.
        for phrase in ["stop music from opening", "turn off apple music", "turn off mac analytics", "turn off personalized ads", "show the library folder"] {
            let top = SearchEngine.shared.searchImmediate(SearchQuery(phrase))[.topHit]?.first
            assertEqual(top?.id, "top-" + MacTweaksProvider.settingsResultID, "'\(phrase)' opens Mac Tweaks' Settings")
            if case .runQuickAction(let script, _) = top?.action { assertEqual(MacTweaksProvider.section(forScript: script), .settings, "...on its section") }
        }
        for word in ["music", "analytics", "library", "dock"] {
            let top = SearchEngine.shared.searchImmediate(SearchQuery(word))[.topHit]?.first
            assertTrue(top?.id != "top-" + MacTweaksProvider.settingsResultID, "'\(word)' stays with its own row")
        }
        assertEqual(SearchEngine.shared.searchImmediate(SearchQuery("restore dock icons"))[.topHit]?.first?.title, "Restore Dock Icons",
                    "'restore dock icons' is the quick action's")
        print("✅ Settings' ticks, provider and search row passed!\n")
    }
}

// MARK: - Background Items (Mac Tweaks phase 4)

/// A fake Mac for Background Items: phase 1's fixture (a fake root and home, the Trash, the
/// administrator batch run as this user, owners, the clock) plus the three launchd folders, a
/// fake `launchctl` keeping launchd's state in files beside it, the journal in memory (each entry
/// kept as its JSON, so every flow round-trips it) and LaunchServices' app names. The real
/// launchctl never runs.
final class BackgroundFixture: @unchecked Sendable {
    let mac: MacTweaksFixture
    let state: String
    let launchctl: String
    let uid = getuid()
    private let lock = NSLock()
    private var stored: [String: Data] = [:]
    private var journalStatus = MacTweaksBackground.JournalStatus.ready
    private var recordFailure: String?
    private var apps: [String: String] = [:]
    private var foreignPaths: Set<String> = []

    init(_ name: String) {
        mac = MacTweaksFixture("bg-" + name)
        state = mac.base + "/launchd"
        launchctl = mac.bin + "/launchctl"
        for folder in [state, mac.home + "/Library/LaunchAgents", mac.root + "/Library/LaunchAgents", mac.root + "/Library/LaunchDaemons"] {
            try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        FileManager.default.createFile(atPath: launchctl, contents: Data(Self.fakeLaunchctl(state: state).utf8),
                                       attributes: [.posixPermissions: 0o755])
    }

    /// launchd in files: `overrides-<domain>` holds `disabled<TAB>label` or `enabled<TAB>label`
    /// lines, `loaded` the loaded targets, `refuse-<verb>` the labels that verb fails for,
    /// `print-status` `<status><TAB><target>` lines, `unreadable-<domain>` makes print-disabled
    /// fail, and `calls` gets every call. Labels are matched as whole fixed lines, so none reads as
    /// an option or a pattern; `bootstrap` reads the label from the plist, as launchd does.
    static func fakeLaunchctl(state: String) -> String {
        """
        #!/bin/sh
        state=\(MacTweaksStorage.shellQuote(state))
        printf '%s\\n' "$*" >> "$state/calls"
        label="${2##*/}"
        domain="${2%/*}"
        key() { printf '%s' "$1" | /usr/bin/tr '/' '-'; }
        has() { [ -f "$2" ] && /usr/bin/grep -q -x -F -e "$1" "$2"; }
        case "$1" in
        print-disabled)
          if [ -f "$state/unreadable-$(key "$2")" ]; then echo 'Bad request.' >&2; exit 64; fi
          printf '\\n\\tdisabled services = {\\n'
          file="$state/overrides-$(key "$2")"
          if [ -f "$file" ]; then
            while IFS='\t' read -r value name; do printf '\\t\\t"%s" => %s\\n' "$name" "$value"; done < "$file"
          fi
          printf '\\t}\\n' ;;
        print)
          if [ -f "$state/print-status" ]; then
            while IFS='\t' read -r status target; do
              if [ "$target" = "$2" ]; then echo 'Unexpected answer.' >&2; exit "$status"; fi
            done < "$state/print-status"
          fi
          if has "$2" "$state/loaded"; then printf '%s = {\\n}\\n' "$2"; exit 0; fi
          printf 'Bad request.\\nCould not find service "%s" in domain\\n' "$label" >&2; exit 113 ;;
        disable|enable)
          if has "$label" "$state/refuse-$1"; then printf 'Could not %s service: 1: Operation not permitted\\n' "$1" >&2; exit 1; fi
          file="$state/overrides-$(key "$domain")"
          /usr/bin/touch "$file"
          /usr/bin/grep -v -x -F -e "disabled\t$label" -e "enabled\t$label" "$file" > "$file.tmp"
          /bin/mv "$file.tmp" "$file"
          printf '%sd\\t%s\\n' "$1" "$label" >> "$file" ;;
        bootout)
          if has "$label" "$state/refuse-bootout"; then echo 'Boot-out failed: 5: Input/output error' >&2; exit 5; fi
          if ! has "$2" "$state/loaded"; then echo 'Boot-out failed: 3: No such process' >&2; exit 3; fi
          /usr/bin/grep -v -x -F -e "$2" "$state/loaded" > "$state/loaded.tmp"
          /bin/mv "$state/loaded.tmp" "$state/loaded" ;;
        bootstrap)
          name=$(/usr/bin/plutil -extract Label raw -o - "$3" 2>/dev/null) || { echo 'Bootstrap failed: 5: Input/output error' >&2; exit 5; }
          if has "disabled\t$name" "$state/overrides-$(key "$2")" || has "$name" "$state/refuse-bootstrap"; then
            echo 'Bootstrap failed: 5: Input/output error' >&2; exit 5
          fi
          if has "$2/$name" "$state/loaded"; then echo 'Bootstrap failed: 37: Operation already in progress' >&2; exit 37; fi
          printf '%s/%s\\n' "$2" "$name" >> "$state/loaded" ;;
        *)
          echo "Unrecognized subcommand: $1" >&2; exit 64 ;;
        esac
        """
    }

    var userAgents: String { mac.home + "/Library/LaunchAgents" }
    var allUsersAgents: String { mac.root + "/Library/LaunchAgents" }
    var daemons: String { mac.root + "/Library/LaunchDaemons" }
    var gui: String { "gui/\(uid)" }
    var trash: String { mac.home + "/.Trash" }

    var environment: MacTweaksProvider.Environment {
        var environment = mac.environment
        let path = launchctl
        environment.backgroundItems.launchctlPath = path
        environment.backgroundItems.launchctl = { MacTweaksBackground.run(path, $0) }
        environment.backgroundItems.appName = { [self] id in locked { apps[id] } }
        environment.backgroundItems.journal = journal
        return environment
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    var journal: MacTweaksBackground.Journal {
        MacTweaksBackground.Journal(
            status: { [self] in locked { journalStatus } },
            entries: { [self] in
                locked { stored.keys.sorted().compactMap { key in stored[key].flatMap { MacTweaksBackground.Entry(key: key, json: $0) } } }
            },
            recordAhead: { [self] entries in
                note("journal record " + entries.map(\.key).sorted().joined(separator: ","))
                return locked { () -> MacTweaksBackground.JournalWrite in
                    if let recordFailure { return .failed(recordFailure) }
                    var added = Set<String>()
                    for entry in entries where stored[entry.key] == nil {
                        stored[entry.key] = entry.json
                        added.insert(entry.key)
                    }
                    return .saved(added: added)
                }
            },
            remove: { [self] keys in
                note("journal remove " + keys.sorted().joined(separator: ","))
                locked { for key in keys { stored[key] = nil } }
                return nil
            },
            update: { [self] entries in
                note("journal update " + entries.map(\.key).sorted().joined(separator: ","))
                return locked { () -> MacTweaksBackground.JournalWrite in
                    if let recordFailure { return .failed(recordFailure) }
                    for entry in entries { stored[entry.key] = entry.json }
                    return .saved(added: Set(entries.map(\.key)))
                }
            })
    }

    func seed(_ entry: MacTweaksBackground.Entry) { locked { stored[entry.key] = entry.json } }
    func entry(_ key: String) -> MacTweaksBackground.Entry? { locked { stored[key].flatMap { MacTweaksBackground.Entry(key: key, json: $0) } } }
    var journalKeys: Set<String> { locked { Set(stored.keys) } }
    func setJournal(_ status: MacTweaksBackground.JournalStatus) { locked { journalStatus = status } }
    func failRecord(_ reason: String?) { locked { recordFailure = reason } }
    func setApp(_ id: String, _ name: String) { locked { apps[id] = name } }
    /// A plist root owns, as everything in /Library is.
    func setForeign(_ path: String) {
        let all = locked { () -> Set<String> in
            foreignPaths.insert(path)
            return foreignPaths
        }
        mac.setForeign(all)
    }

    private func append(_ name: String, _ line: String) {
        let path = state + "/" + name
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        guard let handle = FileHandle(forWritingAtPath: path) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data((line + "\n").utf8))
    }

    private func lines(_ name: String) -> [String] {
        ((try? String(contentsOfFile: state + "/" + name, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private static func fileKey(_ domain: String) -> String { domain.replacingOccurrences(of: "/", with: "-") }

    func note(_ line: String) { append("calls", line) }
    var calls: [String] { lines("calls") }
    /// The calls that would change launchd.
    var writes: [String] {
        calls.filter { ["disable", "enable", "bootout", "bootstrap"].contains(String($0.split(separator: " ").first ?? "")) }
    }
    func clearCalls() { try? FileManager.default.removeItem(atPath: state + "/calls") }
    var loaded: Set<String> { Set(lines("loaded")) }
    func load(_ target: String) { append("loaded", target) }
    func setOverride(_ domain: String, _ label: String, disabled: Bool) {
        append("overrides-" + Self.fileKey(domain), (disabled ? "disabled" : "enabled") + "\t" + label)
    }
    /// launchd's overrides now: label → disabled.
    func overrides(_ domain: String) -> [String: Bool] {
        var list: [String: Bool] = [:]
        for line in lines("overrides-" + Self.fileKey(domain)) {
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            if parts.count == 2 { list[parts[1]] = parts[0] == "disabled" }
        }
        return list
    }
    func refuse(_ verb: String, _ label: String) { append("refuse-" + verb, label) }
    func printStatus(_ target: String, _ status: Int32) { append("print-status", "\(status)\t\(target)") }
    func breakList(_ domain: String) { append("unreadable-" + Self.fileKey(domain), "") }

    @discardableResult
    func plist(_ folder: String, _ file: String, _ dict: [String: Any], binary: Bool = false) -> String {
        let path = folder + "/" + file
        let data = try? PropertyListSerialization.data(fromPropertyList: dict, format: binary ? .binary : .xml, options: 0)
        FileManager.default.createFile(atPath: path, contents: data)
        return path
    }

    /// A plist for `label`, running `program` (by default an app's executable named after the
    /// label's last part, so that is its owner), created unless `present` is false.
    @discardableResult
    func item(_ folder: String, _ label: String, program: String? = nil, present: Bool = true,
              extra: [String: Any] = [:], file: String? = nil) -> String {
        let name = label.split(separator: ".").last.map(String.init) ?? label
        let run = program ?? mac.base + "/Apps/\(name).app/Contents/MacOS/\(name)"
        if present { mac.make(run, bytes: 10) }
        var dict = extra
        dict["Label"] = label
        if dict["ProgramArguments"] == nil { dict["ProgramArguments"] = [run] }
        return plist(folder, file ?? label + ".plist", dict)
    }

    /// The program `item` gives a label by default.
    func program(_ label: String) -> String {
        let name = label.split(separator: ".").last.map(String.init) ?? label
        return mac.base + "/Apps/\(name).app/Contents/MacOS/\(name)"
    }
}

extension TestRunner {
    static func runBackgroundItemsTests() {
        testBackgroundVerdicts()
        testBackgroundScan()
        testBackgroundTurnOffAndOn()
        testBackgroundAdminBatch()
        testBackgroundLeftovers()
        testBackgroundDelete()
        testBackgroundUndo()
        testBackgroundProvider()
        testBackgroundEdgeCases()
        testBackgroundJournalFile()
        testBackgroundUndoEverything()
    }

    /// A scan's row for `label`.
    static func bgRow(_ rows: [MacTweaksRow], _ label: String, system: Bool = false) -> MacTweaksRow? {
        rows.first { $0.id == MacTweaksBackground.key(label: label, system: system) }
    }

    static func bgKey(_ label: String, system: Bool = false) -> String { MacTweaksBackground.key(label: label, system: system) }

    // MARK: Background Items: RemoveMacAI's verdicts, launchd's lists, the runner

    static func testBackgroundVerdicts() {
        print("Testing Background Items verdicts...")
        typealias B = MacTweaksBackground
        func owner(_ label: String, _ program: String, _ arguments: [String] = [], app: String? = nil) -> String {
            B.owner(label: label, program: program, arguments: arguments) { app }
        }
        assertEqual(owner("com.example.sync", "/bin/bash", ["/bin/bash", "/Users/x/bin/sync.sh"]), "sync.sh",
                    "A script is named after itself, not its interpreter (RemoveMacAI's test)")
        assertEqual(owner("dev.orbstack.OrbStack.privhelper", "/Library/PrivilegedHelperTools/dev.orbstack.OrbStack.privhelper"),
                    "OrbStack", "A helper named after its label takes the label's third part")
        assertEqual(owner("com.google.GoogleUpdater.wake",
                          "/Users/x/Library/Application Support/Google/GoogleUpdater/Current/GoogleUpdater.app/Contents/MacOS/GoogleUpdater"),
                    "GoogleUpdater", "An app's executable is named after the app")
        assertEqual(owner("com.docker.vmnetd", "/Library/PrivilegedHelperTools/com.docker.vmnetd", app: "Docker"), "Docker",
                    "Where the label would name it, the app its plist names comes first")
        assertEqual(owner("us.zoom.ZoomDaemon", "/Library/PrivilegedHelperTools/us.zoom.ZoomDaemon"), "ZoomDaemon",
                    "...and without one, the label's third part")
        assertEqual(owner("com.example.helper", "/usr/local/bin/helperd", app: "Example"), "helperd",
                    "An app's name never replaces the name of what it runs")
        assertEqual(owner("local.job", ""), "local.job", "A two-part label with nothing to run names itself")

        assertTrue(B.isUpdater(label: "com.google.GoogleUpdater.wake", program: "/x/GoogleUpdater"), "GoogleUpdater is an updater")
        assertTrue(B.isUpdater(label: "com.microsoft.autoupdate.helper", program: "/x/helper"), "...the label alone can say so")
        assertTrue(!B.isUpdater(label: "com.example.vpn", program: "/Library/Example Updates/vpnd"),
                   "A folder named Updates doesn't make a VPN an updater (RemoveMacAI's test)")

        let fm = FileManager.default
        let base = NSTemporaryDirectory() + "lightspot-bg-verdicts-\(getpid())"
        try? fm.removeItem(atPath: base)
        try? fm.createDirectory(atPath: base, withIntermediateDirectories: true)
        fm.createFile(atPath: base + "/present.sh", contents: Data("echo\n".utf8))
        fm.createFile(atPath: base + "/file", contents: Data())
        try? fm.createDirectory(atPath: base + "/locked", withIntermediateDirectories: false, attributes: [.posixPermissions: 0o000])
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: base + "/locked")
            try? fm.removeItem(atPath: base)
        }
        func leftover(_ program: String, _ arguments: [String] = []) -> Bool {
            B.isLeftover(B.Item(label: "com.example.item", plist: "", place: .userAgents, program: program, arguments: arguments,
                                associatedIDs: [], plistDisabled: false, isLink: false, ownerUID: getuid()))
        }
        let gone = base + "/gone.sh"
        assertTrue(leftover("/Applications/Gone-\(UUID().uuidString).app/Contents/MacOS/helper"), "A deleted app's helper is left over")
        assertTrue(leftover("/bin/bash", ["/bin/bash", gone]), "...and so is a deleted script, judged instead of its interpreter")
        assertTrue(!leftover("/bin/bash", ["/bin/bash", base + "/present.sh"]), "...but not a script that is there")
        assertTrue(!leftover("helper"), "A relative program is never judged")
        assertTrue(!leftover(""), "...nor an empty one")
        assertTrue(!leftover("/bin/bash", ["/bin/bash", "-c", "echo ok", gone]), "Inline code (-c) is never judged")
        assertTrue(!leftover("/bin/zsh", ["/bin/zsh", "-lc", "sync"]), "...nor -lc")
        assertTrue(!leftover("/usr/bin/osascript", ["/usr/bin/osascript", "-e", "beep"]), "...nor osascript -e")
        assertTrue(!leftover("/bin/sh", ["/bin/sh"]), "...nor an interpreter with no script")
        assertTrue(leftover("/bin/zsh", ["/bin/zsh", "-l", gone]), "Options before a script are skipped")
        assertTrue(!leftover(base + "/locked/helper"), "A path Lightspot can't look into (EACCES) is not missing")
        assertTrue(leftover(base + "/file/helper"), "A file in the middle of the path (ENOTDIR) is")

        // lookUp: one component at a time, never into a folder macOS guards.
        let guardedFolder = base + "/Guarded"
        try? fm.createDirectory(atPath: guardedFolder, withIntermediateDirectories: true)
        fm.createFile(atPath: guardedFolder + "/secret.plist", contents: Data())
        try? fm.createSymbolicLink(atPath: base + "/through", withDestinationPath: guardedFolder)
        try? fm.createSymbolicLink(atPath: base + "/loop-a", withDestinationPath: base + "/loop-b")
        try? fm.createSymbolicLink(atPath: base + "/loop-b", withDestinationPath: base + "/loop-a")
        let physicalBase = MacTweaksStorage.resolved(base) ?? base
        let guarded = [physicalBase + "/Guarded"]
        assertEqual(B.lookUp(base + "/present.sh"), .found(physicalBase + "/present.sh", regularFile: true), "A file is found, its links resolved")
        assertEqual(B.lookUp(base + "/nothing"), .missing, "A missing one is missing")
        assertEqual(B.lookUp(base + "/through/secret.plist"), .found(physicalBase + "/Guarded/secret.plist", regularFile: true),
                    "A linked folder is followed")
        assertEqual(B.lookUp(base + "/through/secret.plist", guarded: guarded), .unknown, "...but never into a guarded folder")
        assertEqual(B.lookUp(base + "/loop-a"), .unknown, "A loop of links ends")
        assertEqual(B.lookUp("relative/path"), .unknown, "A relative path says nothing")
        let inGuarded = B.Item(label: "com.example.item", plist: "", place: .userAgents, program: guardedFolder + "/gone", arguments: [],
                               associatedIDs: [], plistDisabled: false, isLink: false, ownerUID: getuid())
        assertTrue(B.isLeftover(inGuarded) && !B.isLeftover(inGuarded, guarded: guarded),
                   "What runs from a guarded folder is never looked at, so never judged gone")

        for label in hostileNames where !label.contains("\"") && !label.contains("\t") && !label.contains("\n") && label.allSatisfy(\.isASCII) {
            assertTrue(B.isActionable(label), "'\(label)' can be handed to launchctl, quoted")
        }
        for label in ["", "a/b", "x \"q\" y", "tab\there", "new\nline", "bell\u{7}", String(repeating: "x", count: 513), "unicode é ü 日本 🙂"] {
            assertTrue(!B.isActionable(label), "'\(label.prefix(16))' can't: launchctl or print-disabled would read it as something else")
        }
        // Why accents can't: a child process gets its arguments decomposed, so é reaches launchctl
        // as e + U+0301 (27.2). Shown, not asserted: the rule stays safe if Foundation changes.
        let spelled = B.run("/usr/bin/printf", ["%s", "\u{E9}"]).output
        print("     (a child process gets é as \(Array(spelled.utf8).map { String(format: "%02x", $0) }.joined(separator: " ")); c3 a9 is as written)")

        let printed = "\n\tdisabled services = {\n\t\t\"com.example.off\" => disabled\n\t\t\"com.example.on\" => enabled\n"
            + "\t\t\"odd => label\" => disabled\n\t}\n"
        assertEqual(B.overrides(printed), ["com.example.off": true, "com.example.on": false, "odd => label": true],
                    "print-disabled as 26.7.2 and 27.2 print it, a label holding => included")
        assertEqual(B.overrides("\"a\" => true\n\"b\" => false\nnot a line\n\"c\" => maybe"), ["a": true, "b": false],
                    "...and as older systems did; anything else is no entry")
        assertEqual([B.Loaded(status: 0), B.Loaded(status: 113), B.Loaded(status: 112), B.Loaded(status: -1)],
                    [.yes, .no, .unknown, .unknown], "print's status: 0 loaded, 113 not, anything else says nothing")
        assertEqual(B.parse(key: "background:gui/com.example.a")?.label, "com.example.a", "A key names its label")
        assertEqual(B.parse(key: "background:system/x")?.system, true, "...and its domain")
        assertTrue(B.parse(key: "service:com.apple.rcd") == nil, "...and no other key is one")

        // The runner: stderr kept (launchctl's reasons are there), stdin closed, a timeout.
        let both = B.run("/bin/sh", ["-c", "echo out; echo err >&2; exit 3"])
        assertTrue(both.status == 3 && both.output.contains("out") && both.output.contains("err"), "The runner keeps stderr and the status")
        let started = Date()
        assertEqual(B.run("/bin/cat", []).status, 0, "...gives stdin /dev/null, so nothing waits on it")
        assertEqual(B.run("/bin/sleep", ["5"], timeout: 1).status, -1, "...and stops a child past its timeout")
        assertTrue(Date().timeIntervalSince(started) < 4, "...without waiting it out")
        print("✅ Background Items verdicts passed!\n")
    }

    // MARK: Background Items: the scan, the states, the rows

    static func testBackgroundScan() {
        print("Testing Background Items scan...")
        typealias B = MacTweaksBackground
        let fx = BackgroundFixture("scan")
        let fm = FileManager.default
        let gui = fx.gui
        let agents = fx.userAgents
        func app(_ name: String) -> String { fx.mac.make(fx.mac.base + "/Apps/\(name).app/Contents/MacOS/\(name)", bytes: 10) }

        // Left out: a Keystone stub, macOS's own, a list, a huge plist, a dot file, another name, a FIFO.
        fx.plist(agents, "com.google.keystone.agent.plist", [:])
        fx.item(agents, "com.apple.helper")
        fm.createFile(atPath: agents + "/array.plist",
                      contents: try? PropertyListSerialization.data(fromPropertyList: ["Label", "x"], format: .xml, options: 0))
        fx.plist(agents, "big.plist", ["Label": "com.example.big", "Program": "/bin/true", "Padding": String(repeating: "x", count: 1_100_000)])
        fx.item(agents, "com.example.shadow", file: "._shadow.plist")
        fx.item(agents, "com.example.notes", file: "notes.txt")
        assertEqual(mkfifo(agents + "/fifo.plist", 0o644), 0, "(a FIFO named like a plist)")

        // Listed.
        fx.plist(agents, "binary.plist", ["Label": "com.example.binary", "Program": app("Binary")], binary: true)
        fx.setOverride(gui, "com.example.binary", disabled: true)
        fx.item(agents, "com.example.agent", extra: ["ProgramArguments": [app("Agent"), "--token=secret"]])
        fx.load(gui + "/com.example.agent")
        fx.item(agents, "com.example.gone", present: false)
        fx.load(gui + "/com.example.gone")
        let elsewhere = fx.mac.base + "/elsewhere"
        try? fm.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        fx.item(elsewhere, "com.example.linked", present: false)
        try? fm.createSymbolicLink(atPath: agents + "/com.example.linked.plist", withDestinationPath: elsewhere + "/com.example.linked.plist")
        // A chain of links, and a relative one as GNU stow makes, are followed; one into
        // Documents, directly or through a linked folder, is never read.
        fx.item(elsewhere, "com.example.chain", file: "real.plist")
        try? fm.createSymbolicLink(atPath: elsewhere + "/hop.plist", withDestinationPath: elsewhere + "/real.plist")
        try? fm.createSymbolicLink(atPath: agents + "/com.example.chain.plist", withDestinationPath: elsewhere + "/hop.plist")
        fx.item(elsewhere, "com.example.stowed")
        try? fm.createSymbolicLink(atPath: agents + "/com.example.stowed.plist", withDestinationPath: "../../../elsewhere/com.example.stowed.plist")
        let documents = fx.mac.home + "/Documents/dotfiles"
        try? fm.createDirectory(atPath: documents, withIntermediateDirectories: true)
        fx.item(documents, "com.example.docs")
        try? fm.createSymbolicLink(atPath: agents + "/com.example.docs.plist", withDestinationPath: documents + "/com.example.docs.plist")
        try? fm.createSymbolicLink(atPath: fx.mac.base + "/dotfiles", withDestinationPath: documents)
        try? fm.createSymbolicLink(atPath: agents + "/com.example.indirect.plist", withDestinationPath: fx.mac.base + "/dotfiles/com.example.docs.plist")
        // What it runs is in Documents: never looked at, so never judged a leftover.
        fx.item(agents, "com.example.documents", program: fx.mac.home + "/Documents/Scripts/sync", present: false)
        fx.item(agents, "com.example.offrun")
        fx.setOverride(gui, "com.example.offrun", disabled: true)
        fx.load(gui + "/com.example.offrun")
        fx.item(agents, "com.example.overridden", extra: ["Disabled": true])
        fx.setOverride(gui, "com.example.overridden", disabled: false)
        let ownoff = fx.item(agents, "com.example.ownoff", extra: ["Disabled": true])
        fx.plist(agents, "com.example.script.plist", ["Label": "com.example.script", "ProgramArguments": ["/bin/bash", fx.mac.base + "/gone/sync.sh"]])
        fx.item(agents, "com.example.unknown")
        fx.printStatus(gui + "/com.example.unknown", 5)
        fx.item(agents, "com.example.updater", program: app("ExampleUpdater"))
        fx.item(agents, "a/b", file: "unsafe.plist")
        fx.item(fx.allUsersAgents, "com.example.agent", program: app("Duplicate"))
        fx.item(fx.allUsersAgents, "com.example.shared")
        let helpers = fx.mac.base + "/PrivilegedHelperTools"
        let daemon = fx.item(fx.daemons, "com.example.daemon", program: helpers + "/com.example.daemon")
        fx.load("system/com.example.daemon")
        let orphan = fx.item(fx.daemons, "com.example.orphan", program: helpers + "/com.example.orphan",
                             extra: ["AssociatedBundleIdentifiers": ["com.example.orphan-app"]])
        let vmnetd = fx.item(fx.daemons, "com.example.vmnetd", program: helpers + "/com.example.vmnetd",
                             extra: ["AssociatedBundleIdentifiers": "com.example.docker"])
        fx.setApp("com.example.docker", "Docker")
        for path in [daemon, orphan, vmnetd] { fx.setForeign(path) }

        let env = fx.environment
        let rows = B.scan(env)
        let agentLabels = ["com.example.binary", "com.example.agent", "com.example.chain", "com.example.documents", "com.example.gone",
                           "com.example.linked", "com.example.offrun", "com.example.overridden", "com.example.ownoff", "com.example.script",
                           "com.example.stowed", "com.example.unknown", "com.example.updater", "a/b", "com.example.shared"]
        let daemonLabels = ["com.example.daemon", "com.example.orphan", "com.example.vmnetd"]
        let expected = agentLabels.map { bgKey($0) } + daemonLabels.map { bgKey($0, system: true) } + [B.loginItemsRowID]
        assertEqual(rows.map(\.id), expected,
                    "Every other app's plist with a Label, by folder and name; no stub, no Apple one, no list, no huge or dot file, no FIFO; the first of a label wins; the Login Items link last")
        assertTrue(fx.calls.allSatisfy { $0.hasPrefix("print-disabled ") || $0.hasPrefix("print ") }, "A scan only reads launchd")
        assertTrue(!fx.calls.contains("print \(gui)/a/b"), "...and never hands launchctl a label it would misread")
        assertTrue(fx.calls.contains("print-disabled system"), "...reading the system list because there are daemons")

        func row(_ label: String, system: Bool = false) -> MacTweaksRow { bgRow(rows, label, system: system)! }
        let states = agentLabels.map { row($0).value } + daemonLabels.map { row($0, system: true).value }
        assertEqual(states, ["Off", "On", "Not loaded", "Not loaded", "On", "Not loaded", "Off", "Not loaded", "Off", "Not loaded",
                             "Not loaded", "Unknown", "Not loaded", "Unknown", "Not loaded", "On", "Not loaded", "Not loaded"],
                    "Off from launchd's override or the plist's own Disabled; else On (print 0), Not loaded (113) or Unknown")
        assertEqual(B.summary(rows: rows, ticked: []),
                    "Found 18 background items from other apps: 3 on, 3 off, 10 not loaded, 2 unknown, 3 leftovers. macOS's own aren't listed.",
                    "The summary counts each state")
        assertEqual(B.summary(rows: rows, ticked: [row("com.example.gone"), row("com.example.script")]),
                    "Found 18 background items from other apps: 3 on, 3 off, 10 not loaded, 2 unknown, 3 leftovers · 2 ticked. macOS's own aren't listed.",
                    "...and the ticks")
        assertTrue(row("com.example.documents").tags.isEmpty && row("com.example.documents").caveat?.contains("What it runs is gone") == false,
                   "What runs from Documents is never looked at, so never judged gone")
        assertEqual(row("com.example.stowed").items.first?.target, agents + "/com.example.stowed.plist", "A followed link keeps its own path")
        assertEqual(MacTweaksTicks.defaults(rows), [bgKey("com.example.gone"), bgKey("com.example.script")],
                    "Only leftovers that can go to the Trash start ticked")

        let agent = row("com.example.agent")
        assertEqual(agent.title, "Agent", "The owner is the title")
        assertEqual(agent.detail, "com.example.agent · " + app("Agent"), "The detail is the label and what it runs, never its arguments")
        assertEqual(agent.items.map(\.target), [agents + "/com.example.agent.plist", "launchctl disable \(gui)/com.example.agent",
                                                "launchctl bootout \(gui)/com.example.agent"],
                    "The plist first (⌥↵ shows it), then the commands its change runs")
        assertEqual(agent.outcome, B.turnOffOutcome, "Ticking an On item turns it off")
        assertEqual(agent.caveat, "Another copy is installed at \(fx.allUsersAgents)/com.example.agent.plist, and launchd runs only one of them. "
                    + B.warning("Agent"), "Anything but an updater carries the warning; a second copy of its label is named")
        assertTrue(agent.tags.isEmpty && agent.symbol == "gearshape" && agent.revealsInFinder && !agent.readOnly, "...and no tag")
        let updater = row("com.example.updater")
        assertTrue(updater.tags == [B.updaterTag] && updater.symbol == "arrow.triangle.2.circlepath", "An updater is tagged")
        assertEqual(updater.caveat, B.notLoadedNote, "...without the warning; not loaded, it says Login Items may have switched it off")
        assertEqual(updater.outcome, B.turnOffIdleOutcome, "...and turning it off keeps it off whatever Login Items says")
        let goneRow = row("com.example.gone")
        assertTrue(goneRow.tags == [B.leftoverTag] && goneRow.isDefault && goneRow.symbol == "questionmark.folder", "A leftover is tagged and ticked")
        assertEqual(goneRow.caveat, "What it runs is gone, so it can't run.", "...says what it runs is gone, and carries no warning")
        assertEqual(goneRow.outcome, B.deleteOutcome, "...and is deleted: its file goes to the Trash")
        assertEqual(goneRow.items.map(\.target), [agents + "/com.example.gone.plist", "launchctl bootout \(gui)/com.example.gone",
                                                  "launchctl disable \(gui)/com.example.gone", "mv ~/Library/LaunchAgents/com.example.gone.plist ~/.Trash/"],
                    "...stopped first while loaded, switched off, then moved, as the plan shows it")
        assertTrue(goneRow.deletes && goneRow.deletion == nil && MacTweaksTicks.canDelete(goneRow),
                   "A leftover's own change is the delete: one action, which ⌫ ticks as Space does")
        let script = row("com.example.script")
        assertTrue(script.title == "sync.sh" && script.tags == [B.leftoverTag], "A deleted script is a leftover named after itself")
        assertEqual(script.detail, "com.example.script · /bin/bash " + fx.mac.base + "/gone/sync.sh", "...shown with its interpreter")
        let linked = row("com.example.linked")
        assertTrue(linked.tags == [B.leftoverTag] && !linked.isDefault && linked.outcome == B.turnOffIdleOutcome,
                   "A leftover whose plist is a link is never moved: it is turned off instead")
        assertTrue(linked.caveat?.hasSuffix("What it runs is gone. Its file is a link, so Lightspot doesn't move it.") == true, "...and says so")
        let offrun = row("com.example.offrun")
        assertEqual(offrun.caveat, "Off, but still running until you log out or restart. " + B.warning("offrun"), "Off but loaded says so")
        assertEqual(offrun.items.count, 2, "...and turning it on only enables it: it is loaded")
        assertEqual(offrun.outcome, B.turnOnOutcome, "Ticking an Off item turns it back on")
        let ownoffRow = row("com.example.ownoff")
        assertEqual(ownoffRow.caveat, "Its own file keeps it off. " + B.warning("ownoff"), "A plist's own Disabled reads Off")
        assertEqual(ownoffRow.items.map(\.target), [ownoff, "launchctl enable \(gui)/com.example.ownoff",
                                                    "launchctl bootstrap \(gui) ~/Library/LaunchAgents/com.example.ownoff.plist"],
                    "...and turning it on enables, then bootstraps it")
        assertEqual(row("com.example.binary").caveat, B.warning("Binary"), "A binary plist reads too; an override is no plist note")
        assertEqual(row("com.example.overridden").caveat, B.notLoadedNote + " " + B.warning("overridden"),
                    "An enabled override beats the plist's own Disabled")
        assertEqual(row("com.example.unknown").caveat, "launchd didn't say whether it's loaded. " + B.warning("unknown"), "Unknown says so")
        let unsafe = row("a/b")
        assertTrue(unsafe.readOnly && unsafe.caveat?.hasPrefix(B.unsafeLabelNote) == true, "A label launchctl would misread is read-only")
        assertEqual(unsafe.items.count, 1, "...and, running nothing, lists no command")
        assertTrue(row("com.example.shared").caveat?.contains("Installed for every account. Turning it off here is for your account only.") == true,
                   "An agent for every account is turned off for this one only")
        let daemonRow = row("com.example.daemon", system: true)
        assertEqual(daemonRow.tags, [B.allUsersTag, MacTweaksStorage.passwordTag], "A daemon is for all users and needs the administrator")
        assertTrue(daemonRow.items.first?.isForeign == true && daemonRow.symbol == "gearshape.2", "...its plist is root's")
        assertEqual(daemonRow.items.dropFirst().map(\.target), ["launchctl disable system/com.example.daemon", "launchctl bootout system/com.example.daemon"],
                    "...and its commands name the system domain")
        assertTrue(row("com.example.orphan", system: true).caveat?.contains("The app it came with (com.example.orphan-app) isn't installed.") == true,
                   "A daemon whose app LaunchServices doesn't know says so")
        let vmnetdRow = row("com.example.vmnetd", system: true)
        assertTrue(vmnetdRow.title == "Docker" && vmnetdRow.caveat?.contains("isn't installed") == false,
                   "...one whose app it knows is named after that app")
        let link = rows.last
        assertTrue(link?.link == .settings(deepLink: B.loginItemsLink) && !MacTweaksTicks.isTickable(link), "The last row opens Login Items")

        assertEqual(B.scan(env, only: [bgKey("com.example.agent"), bgKey("com.example.daemon", system: true)]).map(\.id),
                    [bgKey("com.example.agent"), bgKey("com.example.daemon", system: true)], "The verify pass scans only what it is asked")

        // Plan notes and titles read nothing but the rows.
        let turnedOffNote = "Turned-off items stay off after a restart, until you turn them back on here "
            + "or with Undo everything Lightspot changed, in Settings."
        assertEqual(B.planNotes([agent]), [turnedOffNote], "Turning an agent off needs no password, and the plan says how to undo it")
        assertEqual(B.planNotes([daemonRow]), [turnedOffNote, "Items for all users change for every account on this Mac.", MacTweaksStorage.passwordNote],
                    "A daemon changes for every account and asks for the password")
        assertEqual(B.planNotes([goneRow]), [B.deletedNote], "A leftover's delete says where its file goes and how it comes back, with no app warning")
        assertEqual(B.planNotes([ownoffRow]), [MacTweaksSettings.enabledRecordPlanNote],
                    "Turning one back on says launchd keeps an \"enabled\" record for it")
        assertEqual(B.applyTitle(ticked: [agent, updater]), "Turn off 2 items", "The plan's title: turning off")
        assertEqual(B.applyTitle(ticked: [ownoffRow]), "Turn 1 item back on", "...back on")
        assertEqual(B.applyTitle(ticked: [goneRow, script]), "Delete 2 items", "...deletes")
        assertEqual(B.applyTitle(ticked: [agent, ownoffRow]), "Apply 2 changes", "...or a mix")

        // The journal: what Lightspot turned off; unreadable, the old file kept aside; blocked, read-only.
        fx.seed(B.Entry(item: B.items(env).first { $0.label == "com.example.binary" }!, owner: "Binary",
                        wasDisabled: false, wasLoaded: true, date: Date()))
        fx.setJournal(.unreadable("garbled"))
        let unreadable = B.scan(env)
        assertTrue(bgRow(unreadable, "com.example.binary")?.caveat?.contains("Lightspot turned it off.") == true, "An Off item Lightspot turned off says so")
        assertTrue(bgRow(unreadable, "com.example.agent")?.caveat?.contains(B.unreadableJournalNote) == true,
                   "With the journal unreadable, a turn-off says the old one is kept aside")
        assertTrue(bgRow(unreadable, "com.example.ownoff")?.caveat?.contains(B.unreadableJournalNote) == false, "...a turn-on records nothing")
        let lockedReason = MacTweaksJournal.blockedReason("~/Library/Application Support/Lightspot/tweaks-journal.json")
        assertTrue(lockedReason.hasPrefix(B.blockedPrefix), "(phase 3's blocked reason starts as the section expects)")
        fx.setJournal(.blocked(lockedReason))
        let blocked = B.scan(env)
        assertTrue(blocked.filter { !$0.isLink }.allSatisfy { $0.readOnly && $0.caveat?.hasPrefix(lockedReason) == true },
                   "A blocked journal makes every row read-only, and says why in phase 3's words")
        assertTrue(!MacTweaksTicks.hasTickable(blocked), "...so nothing can be ticked")
        assertTrue(B.summary(rows: blocked, ticked: []).hasSuffix(B.blockedSummary), "...and the summary says so")
        fx.setJournal(.ready)
        fx.breakList("system")
        let unread = B.scan(env)
        let unreadDaemon = bgRow(unread, "com.example.daemon", system: true)
        assertTrue(unreadDaemon?.readOnly == true && unreadDaemon?.caveat?.hasPrefix(B.unreadNote) == true && unreadDaemon?.value == "Unknown",
                   "Without the system list, daemons are read-only")
        assertTrue(bgRow(unread, "com.example.agent")?.readOnly == false, "...and agents are not")
        print("✅ Background Items scan passed!\n")
    }

    // MARK: Background Items: turning user agents off and on

    static func testBackgroundTurnOffAndOn() {
        print("Testing Background Items turn off and on...")
        typealias B = MacTweaksBackground
        let fx = BackgroundFixture("toggle")
        let gui = fx.gui
        for label in ["com.example.a", "com.example.b", "com.example.c", "com.example.d"] { fx.item(fx.userAgents, label) }
        fx.load(gui + "/com.example.a")
        fx.setOverride(gui, "com.example.c", disabled: true)
        fx.setOverride(gui, "com.example.d", disabled: true)
        fx.load(gui + "/com.example.d")
        let env = fx.environment
        let rows = B.scan(env)
        let items = B.items(env)
        func row(_ label: String) -> MacTweaksRow { bgRow(rows, label)! }
        func item(_ label: String) -> B.Item { items.first { $0.label == label }! }
        // An earlier turn-off left a's entry (it wasn't loaded then), and c's.
        fx.seed(B.Entry(item: item("com.example.a"), owner: "a", wasDisabled: false, wasLoaded: false, date: Date()))
        fx.seed(B.Entry(item: item("com.example.c"), owner: "c", wasDisabled: false, wasLoaded: true, date: Date()))
        fx.clearCalls()
        let result = B.apply(["com.example.a", "com.example.b", "com.example.c", "com.example.d"].map(row), env: env)
        let calls = fx.calls
        let recorded = calls.firstIndex { $0.hasPrefix("journal record ") } ?? calls.count
        let firstWrite = calls.firstIndex { fx.writes.contains($0) } ?? calls.count
        assertTrue(recorded < firstWrite, "Turn-offs are journaled before launchctl changes anything")
        assertEqual(calls[recorded], "journal record " + [bgKey("com.example.a"), bgKey("com.example.b")].joined(separator: ","),
                    "...the turn-offs only")
        assertEqual(fx.writes, ["disable \(gui)/com.example.a", "bootout \(gui)/com.example.a", "disable \(gui)/com.example.b",
                                "enable \(gui)/com.example.c", "bootstrap \(gui) \(item("com.example.c").plist)", "enable \(gui)/com.example.d"],
                    "Off is disable, then bootout while loaded; on is enable, then bootstrap while not loaded")
        let overrides = fx.overrides(gui)
        assertEqual([overrides["com.example.a"], overrides["com.example.b"], overrides["com.example.c"], overrides["com.example.d"]],
                    [true, true, false, false], "launchd's switches say what was asked")
        assertEqual(fx.loaded, [gui + "/com.example.c", gui + "/com.example.d"], "a stopped, c started, d still running")
        assertEqual(fx.entry(bgKey("com.example.a"))?.wasLoaded, false, "An earlier entry is never overwritten: the first previous state wins")
        let bEntry = fx.entry(bgKey("com.example.b"))
        assertTrue(bEntry?.wasLoaded == false && bEntry?.wasDisabled == false && bEntry?.owner == "b", "b's entry says it was on but not loaded")
        assertTrue(fx.entry(bgKey("com.example.c")) == nil, "Turning c back on removes its entry")
        assertEqual(result.receipt.headline, "Changed 4 background items.", "The receipt says what happened, on one line")
        assertEqual(result.receipt.lines, ["Turned off: a, b.", "Turned back on: c, d."], "...one wrapped line per kind, as Settings' receipts")
        assertTrue(result.receipt.problems.isEmpty && result.receipt.isSuccess, "...with the green check")
        assertEqual(result.receipt.notes, ["Turn them back on here, or with Undo everything Lightspot changed, in Settings.",
                                           MacTweaksSettings.enabledRecordReceiptNote],
                    "...how to undo it, and that launchd keeps an \"enabled\" record for what came back on")
        assertEqual(result.rescanned.map(\.value), ["Off", "Off", "On", "On"], "The rows are scanned again")
        let log = (try? String(contentsOfFile: fx.mac.home + "/Library/Application Support/Lightspot/mac-tweaks.log", encoding: .utf8)) ?? ""
        assertTrue(log.contains("▸ Background Items") && log.contains("launchctl disable \(gui)/com.example.a: status 0"), "The receipt is logged")

        // Refusals, each verified by reading launchd again.
        let failing = BackgroundFixture("toggle-refused")
        for label in ["com.example.e", "com.example.f", "com.example.g", "com.example.h"] { failing.item(failing.userAgents, label) }
        failing.load(gui + "/com.example.e")
        failing.refuse("bootout", "com.example.e")
        failing.load(gui + "/com.example.f")
        failing.refuse("disable", "com.example.f")
        failing.setOverride(gui, "com.example.g", disabled: true)
        failing.refuse("bootstrap", "com.example.g")
        failing.setOverride(gui, "com.example.h", disabled: true)
        failing.refuse("enable", "com.example.h")
        let failingEnv = failing.environment
        let failingItems = B.items(failingEnv)
        for label in ["com.example.g", "com.example.h"] {
            failing.seed(B.Entry(item: failingItems.first { $0.label == label }!, owner: "x", wasDisabled: false, wasLoaded: true, date: Date()))
        }
        let refused = B.apply(B.scan(failingEnv).filter { !$0.isLink }, env: failingEnv)
        assertEqual(refused.receipt.headline, "Changed 2 background items.", "Only what launchd confirms counts")
        assertEqual(refused.receipt.lines, ["Turned off: e.", "Turned back on: g."], "...by kind")
        assertEqual(refused.receipt.problems, [
            "e is off, but still running until you log out or restart (Input/output error).",
            "f is still on (Operation not permitted).",
            "g is on again, but it didn't load (Input/output error). Login Items & Extensions in System Settings may have it switched off.",
            "h is still off (Operation not permitted).",
        ], "Each refusal is reported in launchctl's words")
        assertTrue(!refused.receipt.isSuccess, "...without the green check")
        assertTrue(failing.loaded.contains(gui + "/com.example.e") && failing.overrides(gui)["com.example.e"] == true, "e is off but still loaded")
        assertTrue(failing.entry(bgKey("com.example.e")) != nil, "...and journaled")
        assertTrue(failing.entry(bgKey("com.example.f")) == nil, "A turn-off that didn't take loses the entry it just wrote")
        assertTrue(failing.entry(bgKey("com.example.g")) == nil && failing.entry(bgKey("com.example.h")) != nil,
                   "A turn-on removes the entry only once launchd says it is on")

        // What changed since the scan.
        let moved = BackgroundFixture("toggle-changed")
        for label in ["com.example.i", "com.example.j", "com.example.k", "com.example.l"] { moved.item(moved.userAgents, label) }
        for label in ["com.example.i", "com.example.j", "com.example.k"] { moved.load(gui + "/" + label) }
        moved.setOverride(gui, "com.example.l", disabled: true)
        let movedEnv = moved.environment
        let movedRows = B.scan(movedEnv).filter { !$0.isLink }
        moved.setOverride(gui, "com.example.i", disabled: true)
        try? FileManager.default.removeItem(atPath: moved.userAgents + "/com.example.j.plist")
        moved.plist(moved.userAgents, "com.example.k.plist", ["Label": "com.example.other", "Program": "/bin/true"])
        _ = B.run(moved.launchctl, ["enable", gui + "/com.example.l"])
        moved.load(gui + "/com.example.l")
        moved.clearCalls()
        let changed = B.apply(movedRows, env: movedEnv)
        assertTrue(moved.writes.isEmpty, "Nothing that changed since the scan is touched")
        assertEqual(changed.receipt.lines, ["Already off: i.", "Already on: l.", "Already gone: j."],
                    "An item already as asked, or gone, is in a line of its kind")
        assertEqual(changed.receipt.problems, ["k changed since the scan, so Lightspot left it alone."], "A different plist is left alone")
        assertEqual(changed.receipt.headline, "Nothing changed.", "...and nothing changed")

        // The journal can't be written: turn-offs don't run; blocked, nothing runs.
        let journal = BackgroundFixture("toggle-journal")
        journal.item(journal.userAgents, "com.example.m")
        journal.load(gui + "/com.example.m")
        journal.item(journal.userAgents, "com.example.n")
        journal.setOverride(gui, "com.example.n", disabled: true)
        let journalEnv = journal.environment
        let journalRows = B.scan(journalEnv).filter { !$0.isLink }
        journal.failRecord("disk full")
        let unsaved = B.apply(journalRows, env: journalEnv)
        assertTrue(!journal.writes.contains { $0.contains("com.example.m") }, "A turn-off that can't be journaled doesn't run")
        assertEqual(unsaved.receipt.problems, ["Lightspot couldn't record what m was, so it left it on: disk full"], "...and says so")
        assertEqual(journal.overrides(gui)["com.example.n"], false, "...while a turn-on, which records nothing, goes ahead")
        journal.failRecord(nil)
        let locked = MacTweaksJournal.blockedReason("~/Library/Application Support/Lightspot/tweaks-journal.json")
        journal.setJournal(.blocked(locked))
        journal.clearCalls()
        let refusedAll = B.apply(journalRows, env: journalEnv)
        assertTrue(journal.writes.isEmpty && refusedAll.receipt.headline == "Nothing changed." && !refusedAll.receipt.isSuccess,
                   "A blocked journal changes nothing at all")
        assertTrue(refusedAll.receipt.problems.contains(locked), "...and says why")
        print("✅ Background Items turn off and on passed!\n")
    }

    // MARK: Background Items: daemons, and leftovers root moves, in one administrator batch

    static func testBackgroundAdminBatch() {
        print("Testing Background Items administrator batch...")
        typealias B = MacTweaksBackground
        let fm = FileManager.default
        let fx = BackgroundFixture("batch")
        let s1 = fx.item(fx.daemons, "com.example.s1")
        fx.load("system/com.example.s1")
        let s2 = fx.item(fx.daemons, "com.example.s2")
        fx.setOverride("system", "com.example.s2", disabled: true)
        let dupDaemon = fx.item(fx.daemons, "com.example.dupdaemon", present: false, file: "dup.plist")
        fx.load("system/com.example.dupdaemon")
        let dupAgent = fx.item(fx.userAgents, "com.example.dupagent", present: false, file: "dup.plist")
        for path in [s1, s2, dupDaemon, dupAgent] { fx.setForeign(path) }
        fx.mac.setDenied([dupAgent])
        let env = fx.environment
        let rows = B.scan(env).filter { !$0.isLink }
        assertEqual(rows.map { B.change(of: $0) }, [.delete, .turnOff, .turnOn, .delete], "(a root-owned agent leftover, then three daemons)")
        assertTrue(rows[0].tags.contains(MacTweaksStorage.passwordTag) && B.needsAdministrator(rows[0]),
                   "A leftover this user can't move may ask for the password")
        let result = B.apply(rows, env: env)
        assertEqual(fx.mac.adminScripts.count, 1, "Every daemon, and every move only root can make, shares one prompt")
        let script = fx.mac.adminScripts.first ?? ""
        assertTrue(script.hasPrefix("exec </dev/null") && script.hasSuffix("exit 0"), "The batch reads no stdin and always exits 0")
        // Written out, not built with the engine's own functions, so a quoting change can't pass unseen.
        let quoted = "'" + fx.launchctl + "'"
        let offStep = "\(quoted) disable 'system/com.example.s1' && if \(quoted) print 'system/com.example.s1' >/dev/null 2>&1; "
            + "then \(quoted) bootout 'system/com.example.s1'; fi"
        let onStep = "\(quoted) enable 'system/com.example.s2' && if ! \(quoted) print 'system/com.example.s2' >/dev/null 2>&1; "
            + "then \(quoted) bootstrap 'system' '\(s2)'; fi"
        assertTrue(script.contains(offStep) && script.contains(onStep), "...naming launchctl by its absolute path, every argument quoted")
        assertTrue(fx.overrides("system")["com.example.s1"] == true && !fx.loaded.contains("system/com.example.s1"), "s1 is off and stopped")
        assertTrue(fx.overrides("system")["com.example.s2"] == false && fx.loaded.contains("system/com.example.s2"), "s2 is on and loaded")
        assertTrue(!fm.fileExists(atPath: dupDaemon) && !fm.fileExists(atPath: dupAgent), "Both leftovers left their folders")
        assertTrue(fm.fileExists(atPath: fx.trash + "/dup.plist") && fm.fileExists(atPath: fx.trash + "/dup 2.plist"),
                   "...for Trash names unique within the batch")
        assertEqual(fx.entry(bgKey("com.example.s1", system: true))?.wasLoaded, true, "The daemon's turn-off was journaled")
        assertEqual(result.receipt.headline, "Changed 4 background items.", "The receipt sums it up")
        assertEqual(result.receipt.lines, ["Turned off: s1.", "Turned back on: s2.",
                                           "Deleted, moved to the Trash: dupagent (~/.Trash/dup 2.plist), dupdaemon (~/.Trash/dup.plist)."],
                    "...one line per kind, each deleted plist with where it went")
        assertTrue(result.receipt.problems.isEmpty, "...with nothing left over")

        // Hostile labels reach launchctl exactly, through /bin/sh -c and do shell script.
        let hostile = BackgroundFixture("batch-hostile")
        let labels = hostileNames.filter { B.isActionable($0) }
        for (index, label) in labels.enumerated() {
            hostile.setForeign(hostile.item(hostile.daemons, label, file: "hostile-\(index).plist"))
            hostile.load("system/" + label)
        }
        let hostileEnv = hostile.environment
        _ = B.apply(B.scan(hostileEnv).filter { !$0.isLink }, env: hostileEnv)
        assertEqual(hostile.mac.adminScripts.count, 1, "\(labels.count) daemons, one prompt")
        let hostileOverrides = hostile.overrides("system")
        for label in labels {
            assertTrue(hostile.calls.contains("disable system/" + label) && hostileOverrides[label] == true
                       && !hostile.loaded.contains("system/" + label), "'\(label)' reached launchctl exactly")
        }
        let three = Array(labels.prefix(3))
        let back = MacTweaksStorage.adminScript(three.map { B.turnOnCommand(hostile.launchctl, "system/" + $0, domain: "system", plist: "", bootstrap: false) },
                                                tag: "__LS_HOSTILE")
        var error: NSDictionary?
        let ran = NSAppleScript(source: QuickActionsProvider.doShellScriptSource(back, administrator: false))?.executeAndReturnError(&error)
        let dialog = MacTweaksStorage.batchResults((ran?.stringValue ?? "").replacingOccurrences(of: "\r", with: "\n"), tag: "__LS_HOSTILE")
        assertTrue(error == nil && dialog.count == 3 && dialog.values.allSatisfy { $0.status == 0 }, "The same steps run under do shell script")
        assertTrue(three.allSatisfy { hostile.overrides("system")[$0] == false }, "...exactly")

        // A cancelled or refused prompt changes no daemon, and keeps no entry it wrote.
        let cancel = BackgroundFixture("batch-cancel")
        cancel.setForeign(cancel.item(cancel.daemons, "com.example.c1"))
        cancel.load("system/com.example.c1")
        let cancelEnv = cancel.environment
        let cancelRows = B.scan(cancelEnv).filter { !$0.isLink }
        cancel.mac.setAdminAnswer(.cancelled)
        let cancelled = B.apply(cancelRows, env: cancelEnv)
        assertEqual(cancelled.receipt.problems, ["c1 is still on (it needs Touch ID or your password, and the prompt was cancelled)."],
                    "A cancelled prompt is reported")
        assertTrue(cancel.overrides("system")["com.example.c1"] == nil && cancel.loaded.contains("system/com.example.c1"), "...and nothing changed")
        assertTrue(cancel.journalKeys.isEmpty && cancel.calls.contains("journal remove " + bgKey("com.example.c1", system: true)),
                   "...the entry written ahead is taken back")
        cancel.mac.setAdminAnswer(.refused("not an administrator"))
        let notAllowed = B.apply(cancelRows, env: cancelEnv)
        assertEqual(notAllowed.receipt.problems, ["c1 is still on (it needs Touch ID or your password, and macOS didn't accept it)."],
                    "A refused one too")
        assertEqual(cancel.mac.adminScripts.count, 2, "One prompt per apply")

        // The live values.
        assertEqual(B.Environment.live.launchctlPath, "/bin/launchctl", "The live batch names /bin/launchctl")
        assertTrue(B.Environment.live.journal == nil && B.Environment.inert.journal == nil,
                   "The live section uses the journal file, through Settings' file system")
        assertEqual(B.Environment.inert.launchctl(["print-disabled", "system"]).status, -1, "The inert environment runs nothing")
        print("✅ Background Items administrator batch passed!\n")
    }

    // MARK: Background Items: leftovers

    static func testBackgroundLeftovers() {
        print("Testing Background Items leftovers...")
        typealias B = MacTweaksBackground
        let fm = FileManager.default
        let fx = BackgroundFixture("leftovers")
        let gui = fx.gui
        let agents = fx.userAgents
        let l1 = fx.item(agents, "com.example.l1", present: false)
        fx.load(gui + "/com.example.l1")
        let l2 = fx.item(agents, "com.example.l2", present: false)
        fx.load(gui + "/com.example.l2")
        fx.refuse("bootout", "com.example.l2")
        let l3 = fx.item(agents, "com.example.l3", present: false)
        let l4 = fx.item(agents, "com.example.l4", present: false)
        let l5 = fx.item(agents, "com.example.l5", present: false)
        let l7 = fx.item(fx.daemons, "com.example.l7", present: false)
        fx.load("system/com.example.l7")
        fx.refuse("bootout", "com.example.l7")
        fx.setForeign(l7)
        fx.mac.setStuck([l4])
        fx.mac.setBroken([l5])
        let env = fx.environment
        let rows = B.scan(env)
        assertEqual(MacTweaksTicks.defaults(rows), Set(["l1", "l2", "l3", "l4", "l5"].map { bgKey("com.example." + $0) } + [bgKey("com.example.l7", system: true)]),
                    "Every leftover starts ticked")
        fx.seed(B.Entry(item: B.items(env).first { $0.label == "com.example.l1" }!, owner: "l1", wasDisabled: false, wasLoaded: true, date: Date()))
        fx.mac.make(fx.program("com.example.l3"), bytes: 10)
        let result = B.apply(rows.filter { !$0.isLink }, env: env)
        assertTrue(!fm.fileExists(atPath: l1) && fm.fileExists(atPath: fx.trash + "/com.example.l1.plist") && !fx.loaded.contains(gui + "/com.example.l1"),
                   "A leftover is stopped, then moved to the Trash")
        let l1Entry = fx.entry(bgKey("com.example.l1"))
        assertTrue(l1Entry?.deleted == true && l1Entry?.trash == fx.trash + "/com.example.l1.plist" && l1Entry?.wasLoaded == true
                   && l1Entry?.wasDisabled == false && fx.overrides(gui)["com.example.l1"] == true,
                   "...switched off, and its entry, the first previous state kept, says where its plist went")
        assertTrue([l2, l3, l4, l5, l7].allSatisfy { fm.fileExists(atPath: $0) }, "Nothing else moved")
        let full = CocoaError(.fileWriteOutOfSpace).localizedDescription
        assertEqual(result.receipt.problems, [
            "l3 stays: what it runs is back.",
            "l2 stays: it was still running after Lightspot stopped it.",
            "l4 is off, but its file stays: macOS didn't let Lightspot move it (\(CocoaError(.fileWriteNoPermission).localizedDescription)).",
            "l5 is off, but its file stays: " + full + (full.hasSuffix(".") ? "" : "."),
            "l7 stays (still running after bootout).",
        ], "One still loaded after bootout stays, as does one whose program came back; one switched off whose move macOS refused says so, "
           + "in macOS's words, one period")
        assertEqual(result.receipt.headline, "Deleted 1 item.", "Only the moved one counts")
        assertTrue(fx.entry(bgKey("com.example.l2")) == nil && fx.entry(bgKey("com.example.l7", system: true)) == nil,
                   "A delete that changed nothing (a refused bootout keeps the plist) takes its entry back")
        assertTrue(["l4", "l5"].allSatisfy { fx.entry(bgKey("com.example." + $0)).map { !$0.deleted && !$0.wasDisabled } == true },
                   "...one that switched the item off before its move failed keeps a turn-off's entry, so Undo everything switches it back on")
        assertTrue(!fx.writes.contains("bootout \(gui)/com.example.l3"), "An item no longer left over isn't even stopped")

        // The folder swapped for a symlink during the prompt: the guard keeps root out of it.
        let swap = BackgroundFixture("leftovers-swap")
        let swapped = swap.item(swap.daemons, "com.example.swapped", present: false)
        swap.setForeign(swapped)
        let swapEnv = swap.environment
        let swapRows = B.scan(swapEnv).filter { !$0.isLink }
        let elsewhere = swap.mac.base + "/elsewhere"
        let realFolder = swap.mac.base + "/daemons-real"
        let folder = swap.daemons
        swap.mac.setBeforeAdmin {
            let fm = FileManager.default
            try? fm.moveItem(atPath: folder, toPath: realFolder)
            try? fm.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
            fm.createFile(atPath: elsewhere + "/com.example.swapped.plist", contents: Data("decoy".utf8))
            try? fm.createSymbolicLink(atPath: folder, withDestinationPath: elsewhere)
        }
        let swapResult = B.apply(swapRows, env: swapEnv)
        assertTrue(fm.fileExists(atPath: elsewhere + "/com.example.swapped.plist") && fm.fileExists(atPath: realFolder + "/com.example.swapped.plist")
                   && !fm.fileExists(atPath: swap.trash + "/com.example.swapped.plist"), "A folder swapped for a symlink keeps root out of it")
        assertEqual(swapResult.receipt.problems, ["swapped is off, but its file stays (the item or the Trash changed before the move)."], "...and says so")
        print("✅ Background Items leftovers passed!\n")
    }

    // MARK: Background Items: delete, and Undo everything putting it back

    static func testBackgroundDelete() {
        print("Testing Background Items delete...")
        typealias B = MacTweaksBackground
        let fm = FileManager.default
        let fx = BackgroundFixture("delete")
        let gui = fx.gui
        func shown(_ path: String) -> String { CleanDevMacEngine.displayPath(path, home: fx.mac.home) }
        let agent = fx.item(fx.userAgents, "com.example.helper")
        fx.load(gui + "/com.example.helper")
        let left = fx.item(fx.userAgents, "com.example.left", present: false)
        let shared = fx.item(fx.allUsersAgents, "com.example.shared")
        fx.setForeign(shared)
        let daemon = fx.item(fx.daemons, "com.example.daemon")
        fx.setForeign(daemon)
        fx.load("system/com.example.daemon")
        let env = fx.environment
        let rows = B.scan(env)
        func row(_ label: String, system: Bool = false) -> MacTweaksRow { bgRow(rows, label, system: system)! }

        // The rows: ⌫'s delete on every changeable item; a leftover's own change is the delete.
        let helper = row("com.example.helper")
        assertTrue(helper.deletion?.outcome == B.deleteOutcome && B.change(of: helper) == .turnOff && !helper.deletes,
                   "An item Space turns off can be deleted with ⌫")
        assertEqual(helper.deletion?.items.map(\.target), [agent, "launchctl bootout \(gui)/com.example.helper",
                                                           "launchctl disable \(gui)/com.example.helper",
                                                           "mv ~/Library/LaunchAgents/com.example.helper.plist ~/.Trash/"],
                    "...its plist first, then the commands a delete equals")
        assertEqual(helper.deletion?.caveat, B.deleteWarning("helper"), "...warning that its app may stop working and put it back")
        assertEqual(helper.deletion?.tags, [], "...and, this account's own, it needs no password")
        let sharedRow = row("com.example.shared"), daemonRow = row("com.example.daemon", system: true), leftRow = row("com.example.left")
        assertEqual(sharedRow.deletion?.tags, [B.allUsersTag, MacTweaksStorage.passwordTag],
                    "One in /Library/LaunchAgents is for all users and may ask for the password")
        assertTrue(sharedRow.deletion?.caveat?.hasPrefix(B.allUsersDeleteNote) == true, "...and says its file goes for every account")
        assertEqual(daemonRow.deletion?.tags, [B.allUsersTag, MacTweaksStorage.passwordTag], "...as a daemon is")
        assertTrue(leftRow.deletes && leftRow.deletion == nil && leftRow.isDefault, "A leftover's own tick is its delete, ticked after a scan")

        // Marking: ⌫ marks and unmarks; it and Space are exclusive on a row; a leftover's ⌫ is Space.
        var ticks = MacTweaksTicks.defaults(rows)
        assertEqual(ticks, [leftRow.id], "Only the leftover starts ticked")
        ticks = MacTweaksTicks.toggled(ticks, helper.id, in: rows)
        ticks = MacTweaksTicks.toggledDeletion(ticks, helper.id, in: rows)
        assertEqual(ticks, [leftRow.id, MacTweaksTicks.deletionKey(helper.id)], "⌫ replaces Space's tick with a delete mark")
        assertEqual(MacTweaksTicks.box(helper, ticks, in: rows), .delete, "...drawn as a trash box")
        assertEqual(MacTweaksTicks.box(leftRow, ticks, in: rows), .delete, "...as a ticked leftover is")
        assertEqual(MacTweaksTicks.toggled(ticks, helper.id, in: rows), [leftRow.id, helper.id], "Space replaces the mark with its own tick")
        assertEqual(MacTweaksTicks.toggledDeletion(ticks, helper.id, in: rows), [leftRow.id], "⌫ again unmarks it")
        assertEqual(MacTweaksTicks.toggledDeletion(ticks, leftRow.id, in: rows), [MacTweaksTicks.deletionKey(helper.id)],
                    "A leftover's ⌫ unticks its delete, as Space would")
        if let link = rows.last { assertEqual(MacTweaksTicks.toggledDeletion(ticks, link.id, in: rows), ticks, "A link can't be deleted") }
        for id in [sharedRow.id, daemonRow.id] { ticks = MacTweaksTicks.toggledDeletion(ticks, id, in: rows) }
        let marked = MacTweaksTicks.ticked(rows, ticks)
        assertEqual(marked.map(\.id), [helper.id, leftRow.id, sharedRow.id, daemonRow.id], "(the rows in scan order)")
        assertEqual(marked.map { B.change(of: $0) }, [.delete, .delete, .delete, .delete], "Every marked row reaches the plan as a delete")
        assertEqual(B.applyTitle(ticked: marked), "Delete 4 items", "The plan's title")
        assertEqual(B.planNotes(marked), ["Items for all users change for every account on this Mac.", MacTweaksStorage.passwordNote,
                                          B.deletedNote, B.deleteAppNote],
                    "The plan: for all users, the password, where the files go and how they come back, and the app's warning")

        // Apply: this account's agents as this user; the shared agent stopped and switched off as
        // this user, its file moved by root; the daemon whole by root; one prompt.
        fx.mac.setDenied([shared])
        let result = B.apply(marked, env: env)
        assertEqual(fx.mac.adminScripts.count, 1, "Every move only root can make, and the daemon, share one prompt")
        let script = fx.mac.adminScripts.first ?? ""
        let quoted = "'" + fx.launchctl + "'"
        assertTrue(script.contains("\(quoted) disable 'system/com.example.daemon' || exit 1; "), "Root stops the daemon, switches it off, then moves it")
        assertTrue(!script.contains("disable '\(gui)/com.example.shared'") && fx.calls.contains("disable \(gui)/com.example.shared"),
                   "...the shared agent was switched off by this user, so root only moves it")
        let moved = [(agent, "com.example.helper.plist"), (left, "com.example.left.plist"), (shared, "com.example.shared.plist"),
                     (daemon, "com.example.daemon.plist")]
        assertTrue(moved.allSatisfy { !fm.fileExists(atPath: $0.0) && fm.fileExists(atPath: fx.trash + "/" + $0.1) }, "Each plist is in the Trash")
        assertTrue(fx.overrides(gui)["com.example.helper"] == true && fx.overrides(gui)["com.example.left"] == true
                   && fx.overrides(gui)["com.example.shared"] == true && fx.overrides("system")["com.example.daemon"] == true,
                   "...each label switched off, so a copy its app writes again won't load")
        assertTrue(!fx.loaded.contains(gui + "/com.example.helper") && !fx.loaded.contains("system/com.example.daemon"), "...and nothing runs")
        let keys = [helper.id, leftRow.id, sharedRow.id, daemonRow.id]
        let entries = keys.compactMap { fx.entry($0) }
        assertEqual(entries.map(\.deleted), [true, true, true, true], "Each delete is journaled")
        assertEqual(entries.map(\.trash), moved.map { Optional(fx.trash + "/" + $0.1) }, "...with where its plist went")
        assertEqual(entries.map(\.plist), moved.map(\.0), "...where it was")
        assertEqual(entries.map(\.wasLoaded), [true, false, false, true], "...and whether it ran")
        assertEqual(result.receipt.headline, "Deleted 4 items.", "The receipt")
        let owners = ["helper", "left", "shared", "daemon"]
        assertEqual(result.receipt.lines, ["Deleted, moved to the Trash: "
                                           + zip(owners, moved).map { "\($0.0) (\(shown(fx.trash + "/" + $0.1.1)))" }.joined(separator: ", ") + "."],
                    "...says where each plist went")
        assertTrue(result.receipt.problems.isEmpty && result.receipt.notes.contains(B.putBackNote(4)), "...and how they come back")
        let calls = fx.calls
        if let recorded = calls.firstIndex(where: { $0.hasPrefix("journal update") }), let stopped = calls.firstIndex(of: "bootout \(gui)/com.example.helper") {
            assertTrue(recorded < stopped, "The journal is written before anything changes")
        } else {
            assertTrue(false, "The delete was journaled and the agent stopped")
        }

        // Undo everything's hook puts each back where it was, as it was. Root's files stay root's
        // in the Trash.
        for name in ["com.example.shared.plist", "com.example.daemon.plist"] { fx.setForeign(fx.trash + "/" + name) }
        let lines = B.undoPlanLines(entries.map { ($0.key, $0.json) }, environment: env)
        assertEqual(lines[helper.id], "helper: its file goes back from the Trash (~/.Trash/com.example.helper.plist) to "
                    + "~/Library/LaunchAgents/com.example.helper.plist, then launchctl enable \(gui)/com.example.helper and launchctl bootstrap.",
                    "The plan line says where the file comes back from and to")
        assertEqual(lines[leftRow.id], "left: its file goes back from the Trash (~/.Trash/com.example.left.plist) to "
                    + "~/Library/LaunchAgents/com.example.left.plist, then launchctl enable \(gui)/com.example.left.",
                    "...and starts only what ran before")
        fx.clearCalls()
        let undo = B.undo(entries, environment: env)
        assertTrue(fx.writes.isEmpty, "Building the hook changes nothing")
        assertEqual(undo.adminKeys, [sharedRow.id, daemonRow.id], "Root puts back root's files, in the one batch")
        assertTrue(undo.adminCommands.allSatisfy { $0.contains("[ -O ") && $0.contains("/usr/bin/stat -f %l") && $0.contains("/bin/mv -n ") },
                   "...a regular file root owns, with one link, never over a file")
        let tag = "__LS_DEL"
        guard case .ran(_, let output) = fx.mac.environment.runAdmin(MacTweaksStorage.adminScript(undo.adminCommands, tag: tag)) else {
            assertTrue(false, "The batch runs")
            return
        }
        let steps = MacTweaksStorage.batchResults(output, tag: tag)
        assertEqual(undo.userSteps(), [], "This account's own come back as this user")
        assertTrue(moved.allSatisfy { fm.fileExists(atPath: $0.0) && !fm.fileExists(atPath: fx.trash + "/" + $0.1) }, "Every plist is back where it was")
        assertTrue([fx.overrides(gui)["com.example.helper"], fx.overrides(gui)["com.example.left"], fx.overrides(gui)["com.example.shared"],
                    fx.overrides("system")["com.example.daemon"]].allSatisfy { $0 == false }, "...switched back on")
        assertEqual(fx.loaded, [gui + "/com.example.helper", "system/com.example.daemon"], "...and started only if it ran before")
        for (index, key) in keys.enumerated() {
            let step = undo.adminKeys.firstIndex(of: key).flatMap { steps[$0 + 1] }
            assertEqual(undo.outcome(key, step), .undone(line: "\(entries[index].owner): its file is back at \(shown(moved[index].0))."),
                        "\(entries[index].owner) is back, so its entry goes")
        }

        // Emptied from the Trash before Undo everything: said and dropped. A file back at its place:
        // never overwritten, switched back on, the Trash copy left. A copy that isn't the file
        // Lightspot moved, or isn't owned as it left it, stays. A path outside the fixed folders too.
        let again = BackgroundFixture("delete-again")
        let againGUI = again.gui
        var plists: [String: String] = [:]
        for name in ["emptied", "back", "swapped", "linked"] {
            plists[name] = again.item(again.userAgents, "com.example." + name)
            again.load(againGUI + "/com.example." + name)
        }
        let rootOwned = again.item(again.daemons, "com.example.mine")
        again.setForeign(rootOwned)
        let againEnv = again.environment
        let againRows = B.scan(againEnv)
        var againTicks = Set<String>()
        for row in againRows where row.deletion != nil { againTicks = MacTweaksTicks.toggledDeletion(againTicks, row.id, in: againRows) }
        let againResult = B.apply(MacTweaksTicks.ticked(againRows, againTicks), env: againEnv)
        assertEqual(againResult.receipt.headline, "Deleted 5 items.", "(five more deleted)")
        let trashOf = { (name: String) in again.trash + "/com.example.\(name).plist" }
        try? fm.removeItem(atPath: trashOf("emptied"))
        again.item(again.userAgents, "com.example.back", extra: ["Note": "written again by its app"])
        try? fm.removeItem(atPath: trashOf("swapped"))
        again.plist(again.trash, "com.example.swapped.plist", ["Label": "com.example.other"])
        let hardLink = again.mac.base + "/elsewhere-linked.plist"
        try? fm.linkItem(atPath: trashOf("linked"), toPath: hardLink)
        // com.example.mine's copy is left this user's: root never puts back a file it doesn't own.
        let evil = B.Entry(item: B.Item(label: "com.example.evil", plist: "/private/tmp/evil.plist", place: .userAgents, program: "", arguments: [],
                                        associatedIDs: [], plistDisabled: false, isLink: false, ownerUID: nil),
                           owner: "evil", wasDisabled: false, wasLoaded: true, date: Date(), deleted: true, trash: again.trash + "/evil.plist")
        let againEntries = ["emptied", "back", "swapped", "linked"].compactMap { again.entry(bgKey("com.example." + $0)) }
            + [again.entry(bgKey("com.example.mine", system: true)), evil].compactMap { $0 }
        assertEqual(againEntries.count, 6, "(every delete journaled)")
        let againLines = B.undoPlanLines(againEntries.map { ($0.key, $0.json) }, environment: againEnv)
        assertEqual(againLines[bgKey("com.example.emptied")],
                    "emptied: its file is no longer in the Trash, so Lightspot can't put it back and drops its entry; launchd keeps its switch off.",
                    "The plan says a file emptied from the Trash can't come back")
        assertEqual(againLines[bgKey("com.example.back")],
                    "back: a file is back at ~/Library/LaunchAgents/com.example.back.plist, so its Trash copy stays; "
                    + "launchd's switch goes back on (launchctl enable \(againGUI)/com.example.back).",
                    "...and one whose place has a file again keeps its Trash copy")
        assertEqual(againLines[evil.key], "evil: kept: Lightspot can't tell where its file was.", "...and one the journal puts elsewhere stays")
        again.clearCalls()
        let againUndo = B.undo(againEntries, environment: againEnv)
        assertTrue(againUndo.adminCommands.isEmpty && againUndo.adminKeys.isEmpty, "Root puts back nothing it doesn't own, nor anything outside its folders")
        assertEqual(againUndo.userSteps(), [], "(this account's steps)")
        assertEqual(againUndo.outcome(bgKey("com.example.emptied"), nil),
                    .dropped(line: "emptied: its file is no longer in the Trash (~/.Trash/com.example.emptied.plist), so Lightspot can't put it back, "
                             + "and dropped its entry. launchd keeps its switch off."),
                    "Emptied from the Trash: said, and its entry dropped")
        assertEqual(againUndo.outcome(bgKey("com.example.back"), nil),
                    .undone(line: "back: a file is back at ~/Library/LaunchAgents/com.example.back.plist, so Lightspot switched it back on. "
                            + "Its Trash copy stays at ~/.Trash/com.example.back.plist."),
                    "A file back at its place is switched back on, and its Trash copy left")
        let backDict = NSDictionary(contentsOfFile: plists["back"] ?? "")
        assertTrue(backDict?["Note"] as? String == "written again by its app" && fm.fileExists(atPath: trashOf("back"))
                   && again.loaded.contains(againGUI + "/com.example.back"), "...never overwritten, and started as it ran before")
        assertEqual(againUndo.outcome(bgKey("com.example.swapped"), nil),
                    .kept(problem: "swapped: the file at ~/.Trash/com.example.swapped.plist isn't the one Lightspot moved there, so Lightspot leaves it."),
                    "A Trash copy with another label stays")
        assertEqual(againUndo.outcome(bgKey("com.example.linked"), nil),
                    .kept(problem: "linked: the file at ~/.Trash/com.example.linked.plist isn't the one Lightspot moved there, so Lightspot leaves it."),
                    "...as does one with a second link")
        assertEqual(againUndo.outcome(bgKey("com.example.mine", system: true), nil),
                    .kept(problem: "mine: its file in the Trash (~/.Trash/com.example.mine.plist) isn't owned as Lightspot left it, "
                          + "so Lightspot doesn't put it back. Move it back yourself."),
                    "...and a daemon's copy root doesn't own")
        assertEqual(againUndo.outcome(evil.key, nil), .kept(problem: "evil: Lightspot can't tell where its file was, so it keeps its entry."),
                    "...and a journal entry naming a place outside the fixed folders")
        assertTrue(!fm.fileExists(atPath: plists["emptied"] ?? "") && !fm.fileExists(atPath: plists["swapped"] ?? "")
                   && !fm.fileExists(atPath: "/private/tmp/evil.plist"), "Nothing it keeps or drops is put anywhere")

        // A refused bootout keeps the plist, and takes the entry back.
        let refused = BackgroundFixture("delete-refused")
        let stuck = refused.item(refused.userAgents, "com.example.stuck")
        refused.load(refused.gui + "/com.example.stuck")
        refused.refuse("bootout", "com.example.stuck")
        let refusedEnv = refused.environment
        let refusedRows = B.scan(refusedEnv)
        let stuckRow = bgRow(refusedRows, "com.example.stuck")!
        let refusedResult = B.apply(MacTweaksTicks.ticked(refusedRows, [MacTweaksTicks.deletionKey(stuckRow.id)]), env: refusedEnv)
        assertTrue(fm.fileExists(atPath: stuck) && refused.loaded.contains(refused.gui + "/com.example.stuck")
                   && refused.overrides(refused.gui)["com.example.stuck"] == nil, "A refused bootout keeps the plist, running and switched on")
        assertEqual(refusedResult.receipt.problems, ["stuck stays: it was still running after Lightspot stopped it."], "...and says so")
        assertTrue(refused.journalKeys.isEmpty, "...its entry taken back")

        // A delete's entry: its JSON adds deleted and trash; a turn-off's stays as it was.
        if let first = entries.first {
            assertEqual(B.Entry(key: first.key, json: first.json), first, "A delete's entry round-trips")
            let object = (try? JSONSerialization.jsonObject(with: first.json)) as? [String: Any] ?? [:]
            assertTrue(object["deleted"] as? Bool == true && object["trash"] as? String == first.trash, "...holding deleted and trash")
            let off = first.notDeleted()
            let offObject = (try? JSONSerialization.jsonObject(with: off.json)) as? [String: Any] ?? [:]
            assertTrue(offObject["deleted"] == nil && offObject["trash"] == nil, "...a turn-off's JSON has neither")
        }
        print("✅ Background Items delete passed!\n")
    }

    // MARK: Background Items: Undo everything's hook, and the journal's entries

    static func testBackgroundUndo() {
        print("Testing Background Items Undo everything hook...")
        typealias B = MacTweaksBackground
        let fx = BackgroundFixture("undo")
        let gui = fx.gui
        for label in ["com.example.a1", "com.example.a2", "com.example.w"] { fx.item(fx.userAgents, label) }
        let s1 = fx.item(fx.daemons, "com.example.s1")
        fx.item(fx.daemons, "com.example.s2")
        for label in ["com.example.a1", "com.example.a2", "com.example.w"] { fx.setOverride(gui, label, disabled: true) }
        for label in ["com.example.s1", "com.example.s2"] { fx.setOverride("system", label, disabled: true) }
        let env = fx.environment
        let current = B.items(env)
        func entry(_ label: String, loaded: Bool, disabled: Bool = false, plist: String? = nil, system: Bool = false) -> B.Entry {
            let item = B.Item(label: label, plist: plist ?? (current.first { $0.label == label }?.plist ?? "/gone/\(label).plist"),
                              place: system ? .daemons : .userAgents, program: "", arguments: [], associatedIDs: [],
                              plistDisabled: false, isLink: false, ownerUID: nil)
            return B.Entry(item: item, owner: label.components(separatedBy: ".").last ?? label, wasDisabled: disabled, wasLoaded: loaded, date: Date())
        }
        let entries = [
            entry("com.example.a1", loaded: true),
            entry("com.example.a2", loaded: false),
            entry("com.example.s1", loaded: true, plist: "/private/tmp/evil.plist", system: true),
            entry("com.example.s2", loaded: false, system: true),
            entry("com.example.w", loaded: true, disabled: true),
            entry("com.example.gone", loaded: true),
            entry("com.apple.Siri.agent", loaded: true),
            entry("a/b", loaded: true),
        ]
        fx.clearCalls()
        let undo = B.undo(entries, environment: env)
        assertTrue(fx.writes.isEmpty, "Building the hook changes nothing")
        assertEqual(undo.adminKeys, [bgKey("com.example.s1", system: true), bgKey("com.example.s2", system: true)],
                    "Each administrator step names the entry it undoes")
        assertEqual(undo.refused, [bgKey("com.apple.Siri.agent"), bgKey("a/b")], "What Lightspot never changes is kept without trying")
        let quoted = "'" + fx.launchctl + "'"
        assertEqual(undo.adminCommands, [
            "\(quoted) enable 'system/com.example.s1' && if ! \(quoted) print 'system/com.example.s1' >/dev/null 2>&1; then \(quoted) bootstrap 'system' '\(s1)'; fi",
            "\(quoted) enable 'system/com.example.s2'",
        ], "Daemons join the one batch: enable, and bootstrap only what was loaded, from the plist the scan found")
        assertTrue(!undo.adminCommands.joined().contains("evil"), "...never a path the journal alone names")
        assertEqual(undo.userSteps(), [], "User agents turn back on as this user")
        if case .ran = fx.mac.environment.runAdmin(MacTweaksStorage.adminScript(undo.adminCommands, tag: "__LS_UNDO")) {} else {
            assertTrue(false, "The batch runs")
        }
        let guiOverrides = fx.overrides(gui)
        let systemOverrides = fx.overrides("system")
        assertEqual([guiOverrides["com.example.a1"], guiOverrides["com.example.a2"], systemOverrides["com.example.s1"], systemOverrides["com.example.s2"]],
                    [false, false, false, false], "Every switch Lightspot turned off is back on")
        assertEqual(guiOverrides["com.example.w"], true, "An item that was off before Lightspot stays off")
        assertEqual(fx.loaded, [gui + "/com.example.a1", "system/com.example.s1"], "Only what was loaded before is started again")
        for done in entries.prefix(4) { assertEqual(undo.outcome(done.key, (0, "")), .undone(line: nil), "\(done.label) is back on, so its entry goes") }
        assertEqual(undo.outcome(entries[4].key, nil), .undone(line: "w: left off, as it was before Lightspot."), "One off before Lightspot stays off")
        assertEqual(undo.outcome(entries[5].key, nil),
                    .dropped(line: "gone: its plist is gone, so Lightspot ran nothing and dropped its entry; launchd keeps its switch off."),
                    "One whose plist is gone runs nothing and is dropped, saying so")
        for kept in entries.suffix(2) { assertEqual(undo.outcome(kept.key, nil), .kept(problem: nil), "\(kept.label)'s entry stays: Lightspot never changes it") }
        assertTrue(!fx.calls.contains { $0.contains("com.apple.Siri.agent") || $0.contains("a/b") }, "...and nothing runs for it")
        assertEqual(B.undoPlanLine(entries[0], userID: fx.uid),
                    "a1: back on and started again (launchctl enable \(gui)/com.example.a1, then launchctl bootstrap).",
                    "The plan line of what was loaded, without the journal's plist path")
        assertEqual(B.undoPlanLine(entries[3], userID: fx.uid),
                    "s2: launchd's switch back on; it wasn't loaded before (launchctl enable system/com.example.s2).", "...of what wasn't")
        assertEqual(B.undoPlanLine(entries[4], userID: fx.uid), "w: it was off before Lightspot, so it stays off.", "...and of what was off")
        assertEqual(B.undoPlanLines([(entries[5].key, entries[5].json), (entries[0].key, entries[0].json)], environment: env), [
            entries[5].key: "gone: its plist is gone, so Lightspot runs nothing and drops its entry; launchd keeps its switch off.",
            entries[0].key: "a1: back on and started again (launchctl enable \(gui)/com.example.a1, then launchctl bootstrap).",
        ], "The plan says an entry whose plist is gone runs nothing and is dropped, looking once for the plists")

        // The entry's JSON: the journal stores it as it is.
        let original = entries[0]
        assertEqual(B.Entry(key: original.key, json: original.json), original, "An entry round-trips through its JSON")
        let object = (try? JSONSerialization.jsonObject(with: original.json)) as? [String: Any] ?? [:]
        assertEqual(Set(object.keys), ["kind", "tweak", "label", "domain", "plist", "owner", "wasDisabled", "wasLoaded", "date"],
                    "It holds what undoing it needs, and phase 3's fields")
        assertTrue(object["kind"] as? String == "background" && object["tweak"] as? String == original.key && object["domain"] as? String == "gui",
                   "...its kind, its key as the tweak, its domain")
        func variant(_ change: (inout [String: Any]) -> Void) -> Data {
            var copy = object
            change(&copy)
            return (try? JSONSerialization.data(withJSONObject: copy)) ?? Data()
        }
        assertTrue(B.Entry(key: original.key, json: variant { $0["future"] = 1 }) != nil, "A field a later version adds is tolerated")
        assertTrue(B.Entry(key: original.key, json: variant { $0["kind"] = "service" }) == nil, "...another kind is not one")
        assertTrue(B.Entry(key: original.key, json: variant { $0["label"] = "com.example.other" }) == nil, "...nor one whose label contradicts its key")
        assertTrue(B.Entry(key: original.key, json: variant { $0["domain"] = "system" }) == nil, "...or its domain")
        assertEqual(B.Entry(key: original.key, json: variant { $0["wasLoaded"] = nil })?.wasLoaded, true,
                    "Without wasLoaded, undo starts the item again, as RemoveMacAI's does")
        assertTrue(B.Entry(key: "pref:x", json: original.json) == nil, "A key of another kind is never one")
        print("✅ Background Items Undo everything hook passed!\n")
    }

    // MARK: Background Items: in the provider

    static func testBackgroundProvider() {
        print("Testing Background Items in the provider...")
        typealias B = MacTweaksBackground
        assertTrue(MacTweaksSection.built.contains(.backgroundItems) && MacTweaksSection.built.last == .backgroundItems,
                   "Background Items is built on every Mac, as the last tab")
        let fx = BackgroundFixture("provider")
        fx.item(fx.userAgents, "com.example.p1")
        fx.load(fx.gui + "/com.example.p1")
        fx.item(fx.userAgents, "com.example.p2", present: false)
        assertTrue(MacTweaksProvider.engine(for: .backgroundItems, environment: fx.environment) != nil, "It has an engine")
        let provider = MacTweaksProvider(environment: fx.environment)
        func wait(_ section: MacTweaksSection = .backgroundItems, _ done: (MacTweaksProvider.SectionState) -> Bool) -> MacTweaksProvider.SectionState {
            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline {
                let state = provider.snapshot[section]
                if done(state) { return state }
                usleep(10_000)
            }
            print("❌ FAIL: \(section.title) never got there; it is at \(provider.snapshot[section].phase)")
            exit(1)
        }
        // Settings scanned first, so the apply below has a scan of it to make stale.
        provider.open(.settings)
        _ = wait(.settings) { $0.phase == .ready }
        provider.open(.backgroundItems)
        let ready = wait { $0.phase == .ready }
        if case .settings(let deepLink)? = ready.rows.last?.link, let url = URL(string: deepLink) {
            assertTrue(deepLink == B.loginItemsLink && SystemSettingsOpener.opensInSystemSettings(url),
                       "The last row opens Login Items through SystemSettingsOpener, as every settings link does")
        } else {
            assertTrue(false, "The last row is a settings link")
        }
        let p1 = bgKey("com.example.p1"), p2 = bgKey("com.example.p2")
        assertEqual(ready.rows.map(\.id), [p1, p2, B.loginItemsRowID], "Opening the section scans it")
        assertEqual(MacTweaksTicks.defaults(ready.rows), [p2], "Only the leftover starts ticked")
        fx.clearCalls()
        let notes = provider.planNotes(.backgroundItems, rows: Array(ready.rows.prefix(2)))
        assertTrue(fx.calls.isEmpty, "The plan reads nothing")
        assertEqual(notes, [B.turnedOffNote, B.deletedNote], "...and says where things go")
        assertEqual(B.summary(rows: ready.rows, ticked: [ready.rows[1]]),
                    "Found 2 background items from other apps: 1 on, 1 not loaded, 1 leftover · 1 ticked. macOS's own aren't listed.",
                    "The summary")
        provider.apply(.backgroundItems, ids: [p1, p2, B.loginItemsRowID])
        let finished = wait { $0.phase == .finished }
        assertEqual(finished.receipt?.headline, "Changed 2 background items.", "Applying ends on a receipt")
        assertEqual(finished.receipt?.lines, ["Turned off: p1.", "Deleted, moved to the Trash: p2 (~/.Trash/com.example.p2.plist)."],
                    "...one line per kind")
        assertTrue(provider.snapshot[.settings].scannedAt == nil,
                   "Settings' scan no longer stands: its Undo everything row lists what Background Items journals")
        assertEqual(finished.rows.map(\.id), [p1, B.loginItemsRowID], "...the leftover's row gone, the link kept")
        assertEqual(finished.rows.first?.value, "Off", "...and the turned-off item reads Off")

        // Which scans an apply makes stale.
        let undoRow = MacTweaksRow(id: MacTweaksSettings.undoEverythingID, symbol: "arrow.uturn.backward", title: "Undo everything", detail: "")
        assertEqual(MacTweaksProvider.staleAfterApply(.backgroundItems, applied: []), [.settings], "A Background Items apply makes Settings' scan stale")
        assertTrue(MacTweaksProvider.staleAfterApply(.settings, applied: [undoRow]).contains(.backgroundItems),
                   "...and Undo everything makes Background Items' stale")
        assertTrue(!MacTweaksProvider.staleAfterApply(.settings, applied: []).contains(.backgroundItems), "...but no other Settings change does")
        assertEqual(MacTweaksProvider.staleAfterApply(.freeUpSpace, applied: []), [], "Free Up Space makes none stale")

        // The search phrases open the section; with System Settings' own terms indexed, as the app
        // has them, a bare word and System Settings' own words keep their Top Hits.
        _ = SettingsProvider.shared.loadSearchTerms()
        for phrase in ["turn off launch agents", "turn off background items", "disable launch agents", "turn off google updater", "launch daemons"] {
            let top = SearchEngine.shared.searchImmediate(SearchQuery(phrase))[.topHit]?.first
            assertEqual(top?.id, "top-" + MacTweaksProvider.backgroundResultID, "'\(phrase)' opens Mac Tweaks' Background Items")
            if case .runQuickAction(let script, _) = top?.action {
                assertEqual(MacTweaksProvider.section(forScript: script), .backgroundItems, "...on its section")
            }
        }
        for (query, title, category) in [("disable", "Accessibility", ResultCategory.systemSettings), ("background items", "Login Items", .systemSettings),
                                         ("login items", "Login Items", .systemSettings), ("launch agents", "Login Items", .systemSettings),
                                         ("launch", "Login Items", .systemSettings), ("background", "Wallpaper", .systemSettings),
                                         ("turn off", "Shut Down", .quickActions)] {
            let results = SearchEngine.shared.searchImmediate(SearchQuery(query))
            let top = results[.topHit]?.first
            assertTrue(top?.title == title && top?.promotedFrom == category, "'\(query)' keeps its Top Hit, \(title): got \(top?.title ?? "none")")
        }
        for phrase in ["background items", "launch agents"] {
            assertTrue((SearchEngine.shared.searchImmediate(SearchQuery(phrase))[.quickActions] ?? []).contains { $0.id == MacTweaksProvider.backgroundResultID },
                       "'\(phrase)' shows Mac Tweaks' row below System Settings' Login Items")
        }
        for word in ["disable", "launch", "background", "agents"] {
            assertTrue((SearchEngine.shared.searchImmediate(SearchQuery(word))[.quickActions] ?? []).allSatisfy { $0.id != MacTweaksProvider.backgroundResultID },
                       "'\(word)' alone never brings the row up: a prefix counts from the phrase's second word")
        }
        SettingsProvider.shared.loadSearchTerms(from: [], languages: ["en"])
        assertTrue(MacTweaksProvider.isOpenScript(MacTweaksProvider.openBackgroundScript), "Its script opens the overlay")
        print("✅ Background Items in the provider passed!\n")
    }

    // MARK: Background Items: edge cases (each one a rule the review probed)

    static func testBackgroundEdgeCases() {
        print("Testing Background Items edge cases...")
        typealias B = MacTweaksBackground
        let fm = FileManager.default

        // launchd's list can't be read once a turn-off ran: the entry written ahead stays, so
        // Undo everything can still turn it back on, and the item counts neither way.
        do {
            let fx = BackgroundFixture("edge-unread")
            fx.item(fx.userAgents, "com.example.p1")
            fx.load(fx.gui + "/com.example.p1")
            var env = fx.environment
            let path = fx.launchctl
            let gui = fx.gui
            env.backgroundItems.launchctl = { arguments in
                let result = B.run(path, arguments)
                if arguments.first == "disable" && result.status == 0 { fx.breakList(gui) }
                return result
            }
            let result = B.apply(B.scan(env).filter { !$0.isLink }, env: env)
            assertTrue(fx.overrides(gui)["com.example.p1"] == true && fx.entry(bgKey("com.example.p1")) != nil,
                       "When launchd's list can't be read after a turn-off, the entry written ahead stays")
            assertEqual(result.receipt.headline, "launchd didn't confirm what changed.", "...the item counts neither way")
            assertEqual(result.receipt.problems, ["p1: launchd didn't say whether it's off now. Lightspot kept its record, "
                                                  + "so Undo everything can still turn it back on."], "...and the receipt says so")
        }

        // An agent for every account: its note follows what Space does; a leftover there is moved
        // out of a folder every account shares, so it is for all users.
        do {
            let fx = BackgroundFixture("edge-allusers")
            let left = fx.item(fx.allUsersAgents, "com.example.allleft", present: false)
            fx.setForeign(left)
            fx.mac.setDenied([left])
            fx.item(fx.allUsersAgents, "com.example.alloff")
            fx.setOverride(fx.gui, "com.example.alloff", disabled: true)
            fx.item(fx.allUsersAgents, "com.example.allon")
            fx.load(fx.gui + "/com.example.allon")
            fx.item(fx.allUsersAgents, "com.example.allmine", present: false)
            let env = fx.environment
            let rows = B.scan(env).filter { !$0.isLink }
            guard let leftRow = bgRow(rows, "com.example.allleft"), let offRow = bgRow(rows, "com.example.alloff"),
                  let onRow = bgRow(rows, "com.example.allon"), let mineRow = bgRow(rows, "com.example.allmine") else {
                assertTrue(false, "(four agents for every account)")
                return
            }
            assertTrue(leftRow.caveat?.contains(B.allUsersDeleteNote) == true
                       && leftRow.tags == [B.leftoverTag, B.allUsersTag, MacTweaksStorage.passwordTag], "A leftover for every account is for all users")
            assertTrue(mineRow.tags == [B.leftoverTag, B.allUsersTag, MacTweaksStorage.passwordTag] && B.needsAdministrator(mineRow)
                       && B.planNotes([mineRow]).contains(MacTweaksStorage.passwordNote),
                       "...whoever owns its file: root moves it out of the shared folder, so it may ask for the password")
            assertTrue(offRow.caveat?.contains("Installed for every account. Turning it back on here is for your account only.") == true,
                       "An Off one says it turns back on for this account")
            assertTrue(onRow.caveat?.contains("Installed for every account. Turning it off here is for your account only.") == true
                       && !onRow.tags.contains(B.allUsersTag), "An On one says it turns off for this account, and isn't for all users")
            assertTrue(B.planNotes([leftRow]).contains("Items for all users change for every account on this Mac."),
                       "The plan says the leftover's move is for every account")
            let result = B.apply([leftRow], env: env)
            assertTrue(result.receipt.headline == "Deleted 1 item." && fx.mac.adminScripts.count == 1 && !fm.fileExists(atPath: left),
                       "...and root moves it, behind one prompt")
        }

        // The guarded folders, in any case and normalization, as the disk reads them; another
        // disk and a cloud folder are never looked at, so nothing there is judged gone.
        do {
            let base = NSTemporaryDirectory() + "lightspot-bg-case-\(getpid())"
            try? fm.removeItem(atPath: base)
            defer { try? fm.removeItem(atPath: base) }
            try? fm.createDirectory(atPath: base + "/Guarded", withIntermediateDirectories: true)
            fm.createFile(atPath: base + "/Guarded/secret.plist", contents: Data())
            let guarded = [(MacTweaksStorage.resolved(base) ?? base) + "/Guarded"]
            for spelling in ["Guarded", "guarded", "GUARDED"] {
                assertEqual(B.lookUp(base + "/" + spelling + "/secret.plist", guarded: guarded), .unknown, "'\(spelling)' is the guarded folder too")
            }
            let fx = BackgroundFixture("edge-case-scan")
            let documents = fx.mac.home + "/Documents/dotfiles"
            try? fm.createDirectory(atPath: documents, withIntermediateDirectories: true)
            fx.item(documents, "com.example.docs")
            try? fm.createSymbolicLink(atPath: fx.userAgents + "/com.example.docs.plist",
                                       withDestinationPath: fx.mac.home + "/documents/dotfiles/com.example.docs.plist")
            fx.item(fx.userAgents, "com.example.docsrun", program: fx.mac.home + "/DOCUMENTS/Scripts/gone", present: false)
            fx.item(fx.userAgents, "com.example.backup", program: "/Volumes/Not-Mounted-\(getpid())/Tools/backup", present: false)
            fx.item(fx.userAgents, "com.example.cloud", program: fx.mac.home + "/Library/CloudStorage/Drive/sync", present: false)
            let rows = B.scan(fx.environment).filter { !$0.isLink }
            assertEqual(rows.map(\.id), [bgKey("com.example.backup"), bgKey("com.example.cloud"), bgKey("com.example.docsrun")],
                        "A link into ~/documents is never read, whatever its case")
            assertTrue(rows.allSatisfy { !$0.tags.contains(B.leftoverTag) && !$0.isDefault && B.change(of: $0) != .delete },
                       "What runs from ~/DOCUMENTS, a disk that isn't mounted or a cloud folder is never judged gone, so never ticked for the Trash")
        }

        // Undo everything's plan promises only what the hook does, and never shows the journal's path.
        do {
            func entry(_ label: String) -> B.Entry {
                let item = B.Item(label: label, plist: "/Library/LaunchAgents/journal-says.plist", place: .userAgents, program: "", arguments: [],
                                  associatedIDs: [], plistDisabled: false, isLink: false, ownerUID: nil)
                return B.Entry(item: item, owner: "owner", wasDisabled: false, wasLoaded: true, date: Date())
            }
            assertEqual(B.undoPlanLine(entry("com.apple.Siri.agent"), userID: 501), "com.apple.Siri.agent: kept: Lightspot can't undo this entry.",
                        "A label Lightspot never changes is kept, and the plan says so")
            assertEqual(B.undoPlanLine(entry("a/b"), userID: 501), "a/b: kept: Lightspot can't undo this entry.", "...as is one launchctl would misread")
            assertTrue(!B.undoPlanLine(entry("com.example.x"), userID: 501).contains("journal-says"), "...and no line shows the journal's plist path")
        }

        // A daemon that is off but still running stops at the next restart, not at a logout.
        do {
            let fx = BackgroundFixture("edge-daemon-running")
            fx.setForeign(fx.item(fx.daemons, "com.example.daemon"))
            fx.setOverride("system", "com.example.daemon", disabled: true)
            fx.load("system/com.example.daemon")
            assertTrue(B.scan(fx.environment).first?.caveat?.hasPrefix("Off, but still running until you restart.") == true,
                       "A daemon runs until the Mac restarts")
        }

        // A turn-off whose loaded state launchd didn't give is never said to be not loaded.
        do {
            let fx = BackgroundFixture("edge-unknown")
            fx.item(fx.userAgents, "com.example.u")
            fx.printStatus(fx.gui + "/com.example.u", 5)
            let env = fx.environment
            let rows = B.scan(env).filter { !$0.isLink }
            let result = B.apply(rows, env: env)
            assertTrue(rows.first?.value == "Unknown" && result.receipt.lines == ["Turned off: u."] && result.receipt.problems.isEmpty,
                       "Unknown is never 'it wasn't loaded'")
        }

        // Undo everything's user step when launchctl refuses without a word: no empty brackets.
        do {
            let fx = BackgroundFixture("edge-undo-empty")
            fx.item(fx.userAgents, "com.example.q")
            fx.setOverride(fx.gui, "com.example.q", disabled: true)
            var env = fx.environment
            let path = fx.launchctl
            env.backgroundItems.launchctl = { arguments in arguments.first == "enable" ? (1, "") : B.run(path, arguments) }
            if let item = B.items(env).first {
                let entry = B.Entry(item: item, owner: "q", wasDisabled: false, wasLoaded: true, date: Date())
                let undo = B.undo([entry], environment: env)
                assertTrue(undo.userSteps().isEmpty && undo.log().contains("launchctl enable \(fx.gui)/com.example.q: status 1"),
                           "The refused enable is logged, not a problem yet")
                assertEqual(undo.outcome(entry.key, nil), .kept(problem: "q: still off."), "A refusal without words gives no empty brackets")
            } else {
                assertTrue(false, "(the agent is listed)")
            }
        }

        // Daemons whose plist names hold quotes, spaces and shell characters, turned back on in the
        // batch: each is bootstrapped from its own plist.
        do {
            let fx = BackgroundFixture("edge-hostile-plists")
            let names = ["a b.plist", "c'd.plist", "dollar $HOME and $(id -u) and `id`.plist", "semi; colon & amp | pipe.plist",
                         "-n starts with a dash.plist", "back\\slash.plist", "x; sudo y.plist", "* glob ?.plist"]
            for (index, name) in names.enumerated() {
                fx.setForeign(fx.item(fx.daemons, "com.example.h\(index)", file: name))
                fx.setOverride("system", "com.example.h\(index)", disabled: true)
            }
            let env = fx.environment
            let rows = B.scan(env).filter { !$0.isLink }
            _ = B.apply(rows, env: env)
            assertTrue(rows.count == names.count && fx.mac.adminScripts.count == 1, "\(names.count) daemons, one prompt")
            let overrides = fx.overrides("system")
            let loaded = fx.loaded
            for index in names.indices {
                assertTrue(overrides["com.example.h\(index)"] == false && loaded.contains("system/com.example.h\(index)"),
                           "'\(names[index])' is enabled and bootstrapped from its own plist")
            }
        }

        // A label launchctl would misread is read-only, and apply refuses it anyway, with that reason.
        do {
            let fx = BackgroundFixture("edge-unsafe-apply")
            fx.item(fx.userAgents, "a/b", file: "unsafe.plist")
            let env = fx.environment
            let rows = B.scan(env).filter { !$0.isLink }
            fx.clearCalls()
            let result = B.apply(rows, env: env)
            assertTrue(rows.first?.readOnly == true && fx.writes.isEmpty, "A label launchctl would misread is never handed to it")
            assertEqual(result.receipt.problems, ["b stays as it is: its label can't be passed to launchctl safely."], "...and apply says why")
        }

        // One label twice: a leftover copy here, a working one for every account. Stopping the
        // copy would stop the shared job, so it is never ticked for the Trash.
        do {
            let fx = BackgroundFixture("edge-dup")
            fx.item(fx.userAgents, "com.example.dup", present: false)
            fx.item(fx.allUsersAgents, "com.example.dup", program: fx.program("com.example.working"))
            fx.load(fx.gui + "/com.example.dup")
            let rows = B.scan(fx.environment).filter { !$0.isLink }
            assertTrue(rows.count == 1 && rows[0].isDefault == false && B.change(of: rows[0]) == .turnOff,
                       "A leftover copy beside a working one is never ticked for the Trash")
            assertTrue(rows.first?.caveat?.contains("Another copy is installed at \(fx.allUsersAgents)/com.example.dup.plist, "
                                                    + "and launchd runs only one of them, so Lightspot moves neither file.") == true, "...and says why")
        }

        // A disable launchctl reports as done but launchd doesn't keep counts for nothing: only
        // reading launchd again decides.
        do {
            let fx = BackgroundFixture("edge-noop-disable")
            fx.item(fx.userAgents, "com.example.n")
            fx.load(fx.gui + "/com.example.n")
            var env = fx.environment
            let path = fx.launchctl
            env.backgroundItems.launchctl = { arguments in arguments.first == "disable" ? (0, "") : B.run(path, arguments) }
            let result = B.apply(B.scan(env).filter { !$0.isLink }, env: env)
            assertTrue(result.receipt.headline == "Nothing changed." && result.receipt.problems == ["n is still on (launchctl reported no error)."],
                       "An agent's disable that exits 0 without effect counts for nothing")
            assertTrue(fx.entry(bgKey("com.example.n")) == nil, "...and the entry written ahead is taken back")
        }
        do {
            let fx = BackgroundFixture("edge-noop-disable-daemon")
            fx.setForeign(fx.item(fx.daemons, "com.example.nd"))
            fx.load("system/com.example.nd")
            let wrapper = fx.mac.bin + "/noop-launchctl"
            fm.createFile(atPath: wrapper, contents: Data("#!/bin/sh\n[ \"$1\" = disable ] && exit 0\nexec \(MacTweaksStorage.shellQuote(fx.launchctl)) \"$@\"\n".utf8),
                          attributes: [.posixPermissions: 0o755])
            var env = fx.environment
            env.backgroundItems.launchctlPath = wrapper
            let result = B.apply(B.scan(env).filter { !$0.isLink }, env: env)
            assertTrue(result.receipt.headline == "Nothing changed." && result.receipt.problems == ["nd is still on (launchctl reported no error)."],
                       "A daemon's batch step that exits 0 without effect counts for nothing")
            assertTrue(fx.overrides("system")["com.example.nd"] == nil && fx.entry(bgKey("com.example.nd", system: true)) == nil,
                       "...and its entry is taken back")
        }

        // A refused disable stops nothing, as the user or as root.
        do {
            let fx = BackgroundFixture("edge-refused-disable")
            fx.item(fx.userAgents, "com.example.ra")
            fx.load(fx.gui + "/com.example.ra")
            fx.refuse("disable", "com.example.ra")
            fx.setForeign(fx.item(fx.daemons, "com.example.rd"))
            fx.load("system/com.example.rd")
            fx.refuse("disable", "com.example.rd")
            let env = fx.environment
            let result = B.apply(B.scan(env).filter { !$0.isLink }, env: env)
            assertTrue(fx.loaded.contains(fx.gui + "/com.example.ra") && fx.loaded.contains("system/com.example.rd")
                       && !fx.writes.contains { $0.hasPrefix("bootout ") }, "A refused disable stops nothing: no bootout runs")
            assertEqual(result.receipt.problems, ["ra is still on (Operation not permitted).", "rd is still on (Operation not permitted)."],
                        "...and each is reported")
        }

        // Undo everything gives root nothing for a daemon no scan finds, whatever the journal says.
        do {
            let fx = BackgroundFixture("edge-undo-unscanned")
            fx.item(fx.daemons, "com.example.real")
            fx.setOverride("system", "com.example.real", disabled: true)
            let item = B.Item(label: "com.example.unscanned", plist: "/private/tmp/edge-unscanned.plist", place: .daemons, program: "",
                              arguments: [], associatedIDs: [], plistDisabled: false, isLink: false, ownerUID: nil)
            let entry = B.Entry(item: item, owner: "unscanned", wasDisabled: false, wasLoaded: true, date: Date())
            let undo = B.undo([entry], environment: fx.environment)
            assertTrue(undo.adminCommands.isEmpty, "A daemon no scan finds gets no root command, the journal's plist path least of all")
            if case .dropped = undo.outcome(entry.key, nil) {} else { assertTrue(false, "...and its entry is dropped: there is nothing to turn back on") }
        }

        // The first previous state survives a later turn-off that fails.
        do {
            let fx = BackgroundFixture("edge-first-previous")
            fx.item(fx.userAgents, "com.example.fp")
            fx.load(fx.gui + "/com.example.fp")
            let env = fx.environment
            let earlier = Date(timeIntervalSince1970: 1_700_000_000)
            if let item = B.items(env).first {
                fx.seed(B.Entry(item: item, owner: "fp", wasDisabled: false, wasLoaded: false, date: earlier))
            }
            fx.refuse("disable", "com.example.fp")
            _ = B.apply(B.scan(env).filter { !$0.isLink }, env: env)
            let kept = fx.entry(bgKey("com.example.fp"))
            assertTrue(kept?.wasLoaded == false && kept?.date == earlier, "A failed turn-off never takes back an earlier entry")
        }

        // The gate's physical half: the home's Library is a link, so the agents folder resolves
        // outside the home. The row is read-only, and apply refuses it, saying why.
        do {
            let fx = BackgroundFixture("edge-linked-library")
            let elsewhere = fx.mac.base + "/OtherLibrary"
            try? fm.moveItem(atPath: fx.mac.home + "/Library", toPath: elsewhere)
            try? fm.createSymbolicLink(atPath: fx.mac.home + "/Library", withDestinationPath: elsewhere)
            let left = fx.item(fx.userAgents, "com.example.ll", present: false)
            fx.setForeign(left)
            fx.mac.setDenied([left])
            let env = fx.environment
            let rows = B.scan(env).filter { !$0.isLink }
            assertTrue(rows.count == 1 && rows[0].readOnly && rows[0].caveat?.hasPrefix(B.elsewhereNote) == true,
                       "A row whose folder resolves elsewhere is read-only")
            let result = B.apply(rows, env: env)
            assertTrue(fx.mac.adminScripts.isEmpty && fm.fileExists(atPath: elsewhere + "/LaunchAgents/com.example.ll.plist"),
                       "...nothing is moved, and nothing asked")
            assertEqual(result.receipt.problems, ["ll stays as it is: a link on the way to its folder leads somewhere else."], "...and apply says why")
        }
        print("✅ Background Items edge cases passed!\n")
    }

    // MARK: Background Items: phase 3's journal file, through the adapter

    static func testBackgroundJournalFile() {
        print("Testing Background Items' journal file...")
        typealias B = MacTweaksBackground
        let fm = FileManager.default
        let fx = BackgroundFixture("journal-file")
        fx.item(fx.userAgents, "com.example.ja")
        fx.load(fx.gui + "/com.example.ja")
        fx.item(fx.userAgents, "com.example.jb")
        var env = fx.environment
        env.backgroundItems.journal = nil
        env.settings.fileSystem = .live
        let url = MacTweaksJournal.url(home: fx.mac.home)
        let journal = B.journal(env)
        let items = B.items(env)
        guard let a = items.first(where: { $0.label == "com.example.ja" }), let b = items.first(where: { $0.label == "com.example.jb" }) else {
            assertTrue(false, "(two agents)")
            return
        }
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let ea = B.Entry(item: a, owner: "ja", wasDisabled: false, wasLoaded: true, date: date)
        let eb = B.Entry(item: b, owner: "jb", wasDisabled: false, wasLoaded: false, date: date)

        // No file: ready and empty, and nothing reads one into being.
        assertEqual(journal.status(), .ready, "Without a file the journal is ready")
        assertTrue(journal.entries().isEmpty && !fm.fileExists(atPath: url.path), "...empty, and reading creates nothing")
        assertEqual(journal.remove([ea.key]), nil, "Removing from no file is nothing to do")
        assertTrue(!fm.fileExists(atPath: url.path), "...and creates no file")

        // Settings' entries and a kind this version doesn't know share the file, byte for byte.
        var shared = MacTweaksJournal()
        shared.recordIfAbsent("pref:com.apple.finder:AppleShowAllFiles",
                              MacTweaksJournal.Entry.pref(tweak: "hidden-files", date: date, domain: "com.apple.finder", key: "AppleShowAllFiles",
                                                          previous: nil, restart: ["Finder"]))
        shared.recordIfAbsent("firmware:x", Data(#"{"kind":"firmware","note":"kept as it is"}"#.utf8))
        try? shared.saveAhead(url: url, fileSystem: .live)
        let before = MacTweaksJournal.load(url: url).journal
        assertEqual(journal.recordAhead([ea, eb]), .saved(added: [ea.key, eb.key]), "Turn-offs are recorded ahead")
        let after = MacTweaksJournal.load(url: url).journal
        assertTrue(after?.json("pref:com.apple.finder:AppleShowAllFiles") == before?.json("pref:com.apple.finder:AppleShowAllFiles")
                   && after?.json("firmware:x") == before?.json("firmware:x") && before?.json("firmware:x") != nil,
                   "...beside Settings' entry and a kind this version doesn't know, both kept byte for byte")
        if let data = after?.json(ea.key), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            assertEqual(Set(object.keys), ["kind", "tweak", "label", "domain", "plist", "owner", "wasDisabled", "wasLoaded", "date"],
                        "An entry holds what Undo everything needs")
            assertTrue(object["kind"] as? String == "background" && object["tweak"] as? String == ea.key && object["domain"] as? String == "gui"
                       && object["label"] as? String == "com.example.ja" && object["wasLoaded"] as? Bool == true
                       && object["date"] as? String == "2027-01-15T08:00:00Z", "...in phase 3's format")
        } else {
            assertTrue(false, "(the entry is a JSON object)")
        }
        assertEqual(journal.entries(), [ea, eb], "The entries read back as written")

        // The first previous state wins, and a call that adds nothing writes nothing.
        let later = B.Entry(item: a, owner: "ja", wasDisabled: false, wasLoaded: false, date: date.addingTimeInterval(60))
        let bytes = fm.contents(atPath: url.path)
        assertEqual(journal.recordAhead([later]), .saved(added: []), "An entry already there is kept")
        assertTrue(fm.contents(atPath: url.path) == bytes && journal.entries().first == ea, "...as it was, the file untouched")

        // A delete's entry is written over the one there, in the journal's canonical form (which
        // uninstall.sh greps for "deleted":true), the rest byte for byte; writing it again writes nothing.
        let deleted = ea.deleting(plist: a.plist, trash: fx.trash + "/com.example.ja.plist")
        let firmware = MacTweaksJournal.load(url: url).journal?.json("firmware:x")
        assertEqual(journal.update([deleted]), .saved(added: [ea.key]), "A delete's entry replaces the turn-off's")
        assertTrue(journal.entries().first == deleted && MacTweaksJournal.load(url: url).journal?.json("firmware:x") == firmware,
                   "...the first previous state kept in it, the other entries byte for byte")
        let stored = MacTweaksJournal.load(url: url).journal?.json(ea.key).map { String(decoding: $0, as: UTF8.self) } ?? ""
        assertTrue(stored.contains("\"deleted\":true") && !stored.contains("\\/"), "...stored compact and canonical, slashes unescaped")
        let unchanged = fm.contents(atPath: url.path)
        assertEqual(journal.update([deleted]), .saved(added: []), "Writing it again adds nothing")
        assertTrue(fm.contents(atPath: url.path) == unchanged, "...and leaves the file untouched")
        _ = journal.update([ea])

        // Removing takes out those keys only; the last entry takes the file with it.
        assertEqual(journal.remove([ea.key]), nil, "An entry is removed")
        assertTrue(journal.entries() == [eb] && MacTweaksJournal.load(url: url).journal?.json("firmware:x") != nil,
                   "...the rest stays, Background Items' and the others'")
        var only = MacTweaksJournal()
        only.recordIfAbsent(eb.key, eb.json)
        try? only.saveAhead(url: url, fileSystem: .live)
        assertEqual(journal.remove([eb.key]), nil, "The last entry is removed")
        assertTrue(!fm.fileExists(atPath: url.path), "...and an empty journal leaves no file")

        // Unreadable: a scan reports it and moves nothing; the first turn-off keeps it aside, and
        // the receipt says where, in Settings' words.
        let folder = url.deletingLastPathComponent().path
        let garbage = Data("{ not json".utf8)
        fm.createFile(atPath: url.path, contents: garbage)
        if case .unreadable(let reason) = journal.status() {
            assertEqual(reason, MacTweaksJournal.unreadableReason("~/Library/Application Support/Lightspot/tweaks-journal.json"),
                        "An unreadable file is reported in phase 3's words")
        } else {
            assertTrue(false, "An unreadable file reads as unreadable")
        }
        let unreadableRows = B.scan(env).filter { !$0.isLink }
        assertTrue(journal.entries().isEmpty && fm.contents(atPath: url.path) == garbage, "...holds nothing readable, and the scan moved nothing")
        assertTrue(bgRow(unreadableRows, "com.example.ja")?.caveat?.contains(B.unreadableJournalNote) == true, "A turn-off row says it is kept aside")
        let keptAside = B.apply(unreadableRows.filter { $0.id == ea.key }, env: env)
        let aside = ((try? fm.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasPrefix("tweaks-journal-unreadable-") }
        assertTrue(aside.count == 1 && fm.contents(atPath: folder + "/" + (aside.first ?? "")) == garbage,
                   "The first turn-off keeps the unreadable file aside, whole")
        assertEqual(keptAside.receipt.notes.first,
                    "Lightspot couldn't read its undo journal, so it kept it as \(aside.first ?? ""). Undo can't put back what that file recorded.",
                    "...and its receipt says where, as Settings' does")
        assertTrue(journal.entries().map(\.key) == [ea.key] && fx.overrides(fx.gui)["com.example.ja"] == true,
                   "...then records the turn-off in a new journal, and turns it off")

        // Blocked: unreadable and unmovable, nothing is written and nothing changes.
        fm.createFile(atPath: url.path, contents: garbage)
        var stuck = MacTweaksJournal.FileSystem.live
        stuck.canRename = { _ in false }
        stuck.move = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        var blockedEnv = env
        blockedEnv.settings.fileSystem = stuck
        let blockedJournal = B.journal(blockedEnv)
        assertTrue(blockedJournal.status().isBlocked, "Unreadable and unmovable is blocked")
        if case .failed = blockedJournal.recordAhead([eb]) {} else { assertTrue(false, "A blocked journal records nothing") }
        assertEqual(fm.contents(atPath: url.path), garbage, "...and its file is never overwritten")
        let blockedRows = B.scan(blockedEnv).filter { !$0.isLink }
        assertTrue(blockedRows.allSatisfy { $0.readOnly && $0.caveat?.hasPrefix(B.blockedPrefix) == true }, "Every row is read-only, saying why")
        fx.clearCalls()
        let refused = B.apply(blockedRows, env: blockedEnv)
        assertTrue(fx.writes.isEmpty && refused.receipt.headline == "Nothing changed.", "...and an apply changes nothing")

        // Kept aside, then the save fails: the receipt still names where the old file went.
        func asideFiles() -> Set<String> { Set(((try? fm.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasPrefix("tweaks-journal-unreadable-") }) }
        fm.createFile(atPath: url.path, contents: garbage)
        var keptThenFull = MacTweaksJournal.FileSystem.live
        keptThenFull.write = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        var keptEnv = env
        keptEnv.settings.fileSystem = keptThenFull
        let asideBefore = asideFiles()
        let keptThenFailed = B.apply(B.scan(keptEnv).filter { $0.id == eb.key }, env: keptEnv)
        let newAside = asideFiles().subtracting(asideBefore)
        assertTrue(newAside.count == 1 && keptThenFailed.receipt.problems.first?.hasPrefix("Lightspot couldn't record what jb was, so it left it on") == true,
                   "An unreadable journal kept aside, then a save that fails: the turn-off doesn't run")
        assertEqual(keptThenFailed.receipt.notes.first,
                    "Lightspot couldn't read its undo journal, so it kept it as \(newAside.first ?? ""). Undo can't put back what that file recorded.",
                    "...and the receipt still names where the old file went")

        // A journal that can't be saved stops the turn-off.
        try? fm.removeItem(atPath: url.path)
        var full = MacTweaksJournal.FileSystem.live
        full.write = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        var fullEnv = env
        fullEnv.settings.fileSystem = full
        let fullRows = B.scan(fullEnv).filter { $0.id == eb.key }
        fx.clearCalls()
        let unsaved = B.apply(fullRows, env: fullEnv)
        assertTrue(fx.writes.isEmpty && unsaved.receipt.problems.first?.hasPrefix("Lightspot couldn't record what jb was, so it left it on") == true,
                   "A journal that can't be saved stops the turn-off")

        // Through the section: a turn-off is in the file, its turn back on takes it out.
        _ = B.apply(B.scan(env).filter { $0.id == eb.key }, env: env)
        assertTrue(MacTweaksJournal.load(url: url).journal?.json(eb.key) != nil && fx.overrides(fx.gui)["com.example.jb"] == true,
                   "A turn-off is journaled in the file")
        let offRows = B.scan(env).filter { $0.id == eb.key }
        assertTrue(offRows.first?.caveat?.contains("Lightspot turned it off.") == true, "...and the next scan says Lightspot did it")
        _ = B.apply(offRows, env: env)
        assertTrue(!fm.fileExists(atPath: url.path) && fx.overrides(fx.gui)["com.example.jb"] == false,
                   "Turning it back on removes the entry, and the empty journal its file")

        // An ordinary Settings apply, on its fixture's store, leaves Background Items' entries
        // byte for byte: wasLoaded false and a field this version doesn't know included.
        let settings = SettingsFixture("bg-entry-kept")
        let keptKey = "background:gui/com.example.kept"
        var both = MacTweaksJournal()
        both.recordIfAbsent("pref:com.apple.dock:show-recents",
                            MacTweaksJournal.Entry.pref(tweak: "dock-recents", date: date, domain: "com.apple.dock", key: "show-recents",
                                                        previous: .int(1), restart: ["Dock"]))
        both.recordIfAbsent(keptKey, Data(#"{"date":"2027-01-15T08:00:00Z","domain":"gui","future":{"kept":[1,2]},"kind":"background","label":"com.example.kept","owner":"kept","plist":"/Library/LaunchAgents/com.example.kept.plist","tweak":"background:gui/com.example.kept","wasDisabled":false,"wasLoaded":false}"#.utf8))
        try? both.saveAhead(url: settings.journalURL)
        let keptBefore = MacTweaksJournal.load(url: settings.journalURL).journal?.json(keptKey)
        settings.apply(["file-extensions"])
        let afterSettings = MacTweaksJournal.load(url: settings.journalURL).journal
        assertTrue(settings.value("NSGlobalDomain", "AppleShowAllExtensions") == .bool(true) && keptBefore != nil
                   && afterSettings?.keys.contains("pref:NSGlobalDomain:AppleShowAllExtensions") == true,
                   "(the Settings apply changed its setting and journaled it)")
        assertEqual(afterSettings?.json(keptKey), keptBefore, "An ordinary Settings apply leaves a background entry byte for byte")
        print("✅ Background Items' journal file passed!\n")
    }

    // MARK: Background Items in Settings' Undo everything, through the real hook

    static func testBackgroundUndoEverything() {
        print("Testing Background Items in Undo everything...")
        typealias B = MacTweaksBackground
        let fm = FileManager.default
        let fx = BackgroundFixture("undo-everything")
        fx.item(fx.userAgents, "com.example.ua")
        fx.load(fx.gui + "/com.example.ua")
        fx.setForeign(fx.item(fx.daemons, "com.example.ud"))
        fx.load("system/com.example.ud")
        fx.setForeign(fx.item(fx.daemons, "com.example.idle"))
        var env = fx.environment
        env.backgroundItems.journal = nil
        env.settings.fileSystem = .live
        let url = MacTweaksJournal.url(home: fx.mac.home)
        let ua = bgKey("com.example.ua"), ud = bgKey("com.example.ud", system: true), idle = bgKey("com.example.idle", system: true)
        let provider = MacTweaksProvider(environment: env)
        func wait(_ section: MacTweaksSection, _ done: (MacTweaksProvider.SectionState) -> Bool) -> MacTweaksProvider.SectionState {
            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline {
                let state = provider.snapshot[section]
                if done(state) { return state }
                usleep(10_000)
            }
            print("❌ FAIL: \(section.title) never got there; it is at \(provider.snapshot[section].phase)")
            exit(1)
        }
        func log() -> String { (try? String(contentsOfFile: fx.mac.home + "/Library/Application Support/Lightspot/mac-tweaks.log", encoding: .utf8)) ?? "" }

        // Turned off here: the agent as the user, the two daemons in one batch, all journaled.
        let off = B.apply(B.scan(env).filter { !$0.isLink }, env: env)
        assertEqual(off.receipt.lines, ["Turned off: ua, idle, ud."], "(three items turned off)")
        assertEqual(MacTweaksJournal.load(url: url).journal?.entries(kind: B.Entry.kind).map(\.key), [ua, idle, ud], "Each turn-off is in the journal file")

        // Settings as the app runs it: the provider's own engine. Undo everything lists each one
        // in Background Items' words, and says the daemons may ask for a password.
        provider.open(.settings)
        let ready = wait(.settings) { $0.phase == .ready }
        guard let undoRow = ready.rows.first(where: { $0.id == MacTweaksSettings.undoEverythingID }) else {
            assertTrue(false, "Undo everything is offered for what Background Items turned off")
            return
        }
        let plan = undoRow.items.map(\.target)
        assertTrue(B.journal(env).entries().allSatisfy { plan.contains(B.undoPlanLine($0, userID: fx.uid)) }
                   && plan.contains("ud: back on and started again (launchctl enable system/com.example.ud, then launchctl bootstrap)."),
                   "Through the provider's engine, its plan lines are Background Items' own")
        let notes = provider.planNotes(.settings, rows: [undoRow])
        assertTrue(notes.contains("Puts back 3 background items Lightspot turned off or deleted.") && notes.contains(MacTweaksStorage.passwordNote)
                   && notes.contains(MacTweaksSettings.backgroundForEveryoneNote),
                   "With daemons journaled and no profile, the plan says macOS may ask for a password, for every account")
        // With the profile installed too, one sentence covers the profile and the daemons; with
        // only an agent journaled and no profile, nothing asks for a password.
        func daemonEntry(_ label: String, system: Bool) -> B.Entry {
            B.Entry(item: B.Item(label: label, plist: (system ? "/Library/LaunchDaemons/" : fx.userAgents + "/") + label + ".plist",
                                 place: system ? .daemons : .userAgents, program: "", arguments: [], associatedIDs: [],
                                 plistDisabled: false, isLink: false, ownerUID: nil),
                    owner: label, wasDisabled: false, wasLoaded: true, date: Date())
        }
        for (name, system, profile) in [("notes-profile", true, true), ("notes-agent", false, false)] {
            let other = SettingsFixture(name)
            var entries = MacTweaksJournal()
            let entry = daemonEntry("com.example.n", system: system)
            entries.recordIfAbsent(entry.key, entry.json)
            try? entries.saveAhead(url: other.journalURL)
            if profile { other.installProfile(.init(ai: nil, tweaks: ["analytics"])) }
            guard let row = other.row(MacTweaksSettings.undoEverythingID) else { continue }
            let otherNotes = MacTweaksSettings.planNotes(ticked: [row], context: other.reading)
            if profile {
                assertTrue(otherNotes.contains("Lightspot asks for your administrator password to remove its profile and turn background items "
                                               + "for every account back on.") && otherNotes.contains(MacTweaksSettings.backgroundForEveryoneNote)
                           && !otherNotes.contains(MacTweaksStorage.passwordNote),
                           "With the profile installed, one sentence covers the profile and the daemons")
            } else {
                assertTrue(!otherNotes.contains(MacTweaksStorage.passwordNote) && !otherNotes.contains(MacTweaksSettings.backgroundForEveryoneNote),
                           "An agent alone asks for no password and changes no other account")
            }
        }
        let asked = fx.mac.adminScripts.count
        provider.apply(.settings, ids: [MacTweaksSettings.undoEverythingID])
        let undone = wait(.settings) { $0.phase == .finished }
        assertEqual(fx.mac.adminScripts.count, asked + 1, "Undo everything asks once")
        let script = fx.mac.adminScripts.last ?? ""
        assertTrue(!script.contains("/usr/bin/profiles") && script.contains("enable 'system/com.example.ud'")
                   && script.contains("enable 'system/com.example.idle'") && !script.contains("com.example.ua"),
                   "...one batch for the daemons, no profile to remove, the agent left to this user")
        assertTrue(fx.overrides(fx.gui)["com.example.ua"] == false && fx.loaded.contains(fx.gui + "/com.example.ua"), "The agent is on and running again")
        assertTrue(fx.overrides("system")["com.example.ud"] == false && fx.loaded.contains("system/com.example.ud"), "...as is the daemon that ran")
        assertTrue(fx.overrides("system")["com.example.idle"] == false && !fx.loaded.contains("system/com.example.idle"),
                   "...and the one that wasn't loaded is switched back on, not started")
        assertTrue(!fm.fileExists(atPath: url.path), "Every entry went, and with them the journal file")
        assertEqual(undone.receipt?.headline, "Everything Lightspot changed is back.", "The receipt says so")
        assertTrue(log().contains("launchctl enable \(fx.gui)/com.example.ua: status 0") && log().contains("\(ud): back as it was"),
                   "The log has the agent's launchctl calls and each entry's outcome")

        // A stale plan never drives Undo everything: Settings shows its rows, Background Items
        // applies, and an apply from those rows scans again instead.
        _ = B.apply(B.scan(env).filter { $0.id == ua }, env: env)
        provider.startScan(.settings, force: true)
        _ = wait(.settings) { $0.phase == .ready && $0.rows.contains { $0.id == MacTweaksSettings.undoEverythingID } }
        provider.open(.backgroundItems)
        _ = wait(.backgroundItems) { $0.phase == .ready }
        provider.apply(.backgroundItems, ids: [idle])
        _ = wait(.backgroundItems) { $0.phase == .finished }
        assertTrue(provider.snapshot[.settings].isStale, "Background Items' apply makes Settings' rows stale")
        let scriptsBefore = fx.mac.adminScripts.count
        provider.apply(.settings, ids: [MacTweaksSettings.undoEverythingID])
        let rescanned = wait(.settings) { $0.phase == .ready && !$0.isStale }
        assertTrue(rescanned.receipt == nil && fx.mac.adminScripts.count == scriptsBefore
                   && B.journal(env).entries().map(\.key) == [ua, idle] && fx.overrides(fx.gui)["com.example.ua"] == true,
                   "An apply from stale rows changes nothing and scans again")
        assertTrue(rescanned.rows.first { $0.id == MacTweaksSettings.undoEverythingID }?.items.count == 2,
                   "...and the new rows list both entries")

        // A daemon root refuses, an entry that doesn't decode and one whose plist is gone: each
        // is said, the refusal in launchctl's words; the static engine, as tests build it.
        _ = B.apply(B.scan(env).filter { $0.id == ud }, env: env)
        fx.refuse("enable", "com.example.ud")
        let broken = bgKey("com.example.broken")
        let gone = B.Entry(item: B.Item(label: "com.example.gone", plist: fx.userAgents + "/com.example.gone.plist", place: .userAgents,
                                        program: "", arguments: [], associatedIDs: [], plistDisabled: false, isLink: false, ownerUID: nil),
                           owner: "gone", wasDisabled: false, wasLoaded: true, date: Date())
        var seeded = MacTweaksJournal.load(url: url).journal ?? MacTweaksJournal()
        seeded.recordIfAbsent(broken, Data(#"{"kind":"background","label":"com.example.other","wasDisabled":false}"#.utf8))
        seeded.recordIfAbsent(gone.key, gone.json)
        try? seeded.saveAhead(url: url, fileSystem: .live)
        guard let settings = MacTweaksProvider.engine(for: .settings, environment: env),
              let again = settings.scan(only: nil, progress: nil).first(where: { $0.id == MacTweaksSettings.undoEverythingID }) else {
            assertTrue(false, "(Undo everything again)")
            return
        }
        let lines = again.items.map(\.target)
        assertTrue(lines.contains(broken + ": kept, its journal entry can't be read, so Lightspot can't tell what to put back")
                   && lines.contains("gone: its plist is gone, so Lightspot runs nothing and drops its entry; launchd keeps its switch off."),
                   "The plan says what is kept and what is dropped without running anything")
        let result = settings.apply([again], progress: nil)
        assertTrue(result.receipt.problems.contains("ud: still off (Operation not permitted)."), "A daemon root refuses is said, in launchctl's words")
        assertTrue(result.receipt.notes.contains("Kept: 1 background item whose journal entry can't be read, so Lightspot can't tell what to put back (\(broken))."),
                   "...an entry that doesn't decode is noted as kept")
        assertTrue(result.receipt.lines.contains("gone: its plist is gone, so Lightspot ran nothing and dropped its entry; launchd keeps its switch off."),
                   "...and one whose plist is gone is dropped, saying nothing ran")
        assertEqual(result.receipt.headline, "Some changes couldn't be undone.", "...so the receipt never says everything is back")
        let left = Set(MacTweaksJournal.load(url: url).journal?.keys ?? [])
        assertEqual(left, [ud, broken], "The refused daemon's entry and the unreadable one stay; the others went")
        assertTrue(log().contains("\(ud): kept (ud: still off (Operation not permitted).)") && log().contains("\(gone.key): its plist is gone"),
                   "The log has each entry's outcome")
        print("✅ Background Items in Undo everything passed!\n")
    }
}
