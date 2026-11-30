import Testing
@testable import JarvisCore

@Suite struct PermissionPolicyTests {
    func req(_ tool: String, _ input: JSONValue = .object([:])) -> PermissionRequest {
        PermissionRequest(requestID: "r1", toolName: tool, input: input, toolUseID: nil)
    }

    @Test func readOnlyToolsAutoAllowed() {
        #expect(!PermissionPolicy.needsConfirmation(req("Read")))
        #expect(!PermissionPolicy.needsConfirmation(req("Grep")))
        #expect(!PermissionPolicy.needsConfirmation(req("mcp__claude_ai_Gmail__search_threads")))
    }

    @Test func mutatingToolsNeedConfirmation() {
        for t in ["Write", "Edit", "Bash", "mcp__claude_ai_Gmail__send_message", "mcp__claude_ai_Google_Calendar__create_event"] {
            #expect(PermissionPolicy.needsConfirmation(req(t)), "\(t)")
        }
    }

    @Test func summaryForBash() {
        let s = PermissionPolicy.summary(req("Bash", .object(["command": .string("rm -rf ~/tmp/x")])))
        #expect(s.contains("run"))
        #expect(s.contains("rm -rf ~/tmp/x"))
        let w = PermissionPolicy.summary(req("Write", .object(["file_path": .string("/a/b/notes.txt")])))
        #expect(w.contains("notes.txt"))
        let m = PermissionPolicy.summary(req("mcp__claude_ai_Gmail__send_message"))
        #expect(m.contains("send message"))
    }

    @Test func mutatingVerbInReadPrefixedMcpNeedsConfirmation() {
        #expect(PermissionPolicy.needsConfirmation(req("mcp__x__get_and_delete")))
        #expect(PermissionPolicy.needsConfirmation(req("mcp__x__fetchAndSend")))
        #expect(!PermissionPolicy.needsConfirmation(req("mcp__x__getSettings")))
    }

    @Test func bashSummaryTruncated() {
        let long = String(repeating: "a", count: 200)
        let s = PermissionPolicy.summary(req("Bash", .object(["command": .string(long)])))
        #expect(s.count < 120)
        #expect(s.hasSuffix("…"))
    }

    @Test func onlyReadVerbFirstIsAutoAllowed() {
        for t in ["mcp__db__query", "mcp__fs__find_and_replace", "mcp__x__search_and_replace",
                  "mcp__x__getURLDelete", "mcp__x__list_and_execute", "mcp__x__get_then_run",
                  "mcp__x__readAndUpload", "mcp__x__fetch_and_share", "mcp__x__get_and_publish",
                  "mcp__x__find_and_submit", "mcp__x__get_or_insert", "mcp__x__get_and_rename",
                  "mcp__x__get_and_copy", "mcp__x__get_and_invite", "mcp__x__get_and_reply",
                  "mcp__x__get_and_forward", "mcp__x__get_and_draft", "mcp__x__get_and_schedule",
                  "mcp__x__get_and_accept", "mcp__x__get_and_decline", "mcp__x__get_and_purchase",
                  "mcp__x__get_and_pay", "mcp__x__get_and_order", "mcp__x__get_and_book",
                  "mcp__x__get_and_edit", "mcp__x__delete_and_get", "mcp__x__update_list",
                  "mcp__x__searchDeletes", "mcp__x__get_created", "mcp__x__list_sending",
                  "mcp__x__get_copies", "mcp__x__find_running", "mcp__x__forget_items"] {
            #expect(PermissionPolicy.needsConfirmation(req(t)), "\(t)")
        }
        for t in ["mcp__x__get_events", "mcp__x__listCalendars", "mcp__x__search_threads",
                  "mcp__x__read_file", "mcp__x__find_contacts", "mcp__x__fetchURL",
                  "mcp__x__getURLInfo", "mcp__x__gets_profile"] {
            #expect(!PermissionPolicy.needsConfirmation(req(t)), "\(t)")
        }
    }

    @Test func wordsSplitCamelSnakeAndAcronyms() {
        #expect(PermissionPolicy.words(of: "getURLDelete") == ["get", "url", "delete"])
        #expect(PermissionPolicy.words(of: "find_and_replace") == ["find", "and", "replace"])
        #expect(PermissionPolicy.words(of: "fetchHTMLPage2") == ["fetch", "html", "page2"])
        #expect(PermissionPolicy.words(of: "list-items") == ["list", "items"])
    }

    @Test func detailShowsFullCommandPathAndInput() {
        let long = String(repeating: "a", count: 300)
        #expect(PermissionPolicy.detail(req("Bash", .object(["command": .string(long)]))) == long)
        #expect(PermissionPolicy.detail(req("Write", .object(["file_path": .string("/a/b/notes.txt")]))) == "/a/b/notes.txt")
        #expect(PermissionPolicy.detail(req("NotebookEdit", .object(["notebook_path": .string("/n/x.ipynb")]))) == "/n/x.ipynb")
        let mcp = PermissionPolicy.detail(req("mcp__claude_ai_Gmail__send_message", .object([
            "to": .string("a@b.com"), "subject": .string("Hi"), "body": .string("See https://x.y/z"),
        ])))
        #expect(mcp == """
        {
          "body" : "See https://x.y/z",
          "subject" : "Hi",
          "to" : "a@b.com"
        }
        """)
        // No path: falls back to the input.
        #expect(PermissionPolicy.detail(req("Write", .object(["content": .string("x")]))).contains("\"content\""))
    }

    @Test func detailIsCapped() {
        let huge = String(repeating: "b", count: 5000)
        let d = PermissionPolicy.detail(req("Bash", .object(["command": .string(huge)])))
        #expect(d.count == PermissionPolicy.detailLimit + 1)
        #expect(d.hasSuffix("…"))
    }
}
