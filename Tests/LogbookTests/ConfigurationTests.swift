import XCTest

@testable import LogbookCore

final class ConfigurationTests: XCTestCase {
  private let sample = """
    # Everything Logbook knows about
    version: 1

    workspaces:
      # Day job
      - name: work
        root: ~/dev/work
        repositories: [api, "web app"]   # two for now

      # Mine
      - name: personal
        root: ~/dev/personal  # the big one
        defaults:
          remote: git@github.com-personal:me/{name}.git
          protected: [main]
        repositories:
          - ai-tooling
          # Built by Xcode Cloud, which needs the plain host
          - name: bioskop-ios
            remote: git@github.com:me/bioskop-ios.git
            checks:
              - make test
          - scratch

    """

  private func edit(_ text: String, _ edit: ConfigurationEdit) throws -> String { try LogbookConfiguration.editing(text, with: edit).text }

  /// The lines an edit took away and added, which is how a change that touches too much shows up.
  private func changes(_ edit: ConfigurationEdit) throws -> (removed: [String], added: [String]) {
    let before = sample.components(separatedBy: "\n")
    let after = try self.edit(sample, edit).components(separatedBy: "\n")
    let difference = after.difference(from: before)
    return (
      difference.removals.map { if case .remove(_, let line, _) = $0 { line } else { "" } },
      difference.insertions.map { if case .insert(_, let line, _) = $0 { line } else { "" } }
    )
  }

  func testReadsWorkspacesRepositoriesAndOverrides() throws {
    let configuration = try LogbookConfiguration(text: sample)
    XCTAssertEqual(
      configuration,
      LogbookConfiguration(workspaces: [
        .init(name: "work", root: "~/dev/work", repositories: [.init(name: "api"), .init(name: "web app")]),
        .init(
          name: "personal", root: "~/dev/personal", remote: "git@github.com-personal:me/{name}.git", protectedBranches: ["main"],
          repositories: [
            .init(name: "ai-tooling"),
            .init(name: "bioskop-ios", remote: .address("git@github.com:me/bioskop-ios.git"), checks: ["make test"]),
            .init(name: "scratch"),
          ]),
      ]))
    let personal = configuration.workspaces[1]
    XCTAssertEqual(personal.remote(for: personal.repositories[0]), "git@github.com-personal:me/ai-tooling.git")
    XCTAssertEqual(personal.remote(for: personal.repositories[1]), "git@github.com:me/bioskop-ios.git")
    XCTAssertNil(personal.remote(for: .init(name: "notes", remote: .noRemote)))
  }

  func testARepositoryHasTheSettingsOfItsWorkspaceUnlessItHasItsOwn() {
    let configuration = LogbookConfiguration(workspaces: [
      .init(
        name: "a", root: "~/a", remote: "h:{name}", worktrees: "trees", protectedBranches: ["main", "release"],
        repositories: [.init(name: "x/y"), .init(name: "z", remote: .noRemote, protectedBranches: ["trunk"], checks: ["make test"])])
    ])
    let root = WorkspaceRoot(id: "1", path: "/home/a", name: "a", addedAt: Date(timeIntervalSince1970: 0))
    let other = WorkspaceRoot(id: "2", path: "/home/a", name: "b", addedAt: Date(timeIntervalSince1970: 0))
    let first = configuration.settings(ofRepositoryAt: "/home/a/x/y", in: root)
    XCTAssertEqual([first.workspace, first.remote, first.worktrees], ["a", "h:x/y", "trees"])
    XCTAssertEqual(first.protectedBranches, ["main", "release"])
    let second = configuration.settings(ofRepositoryAt: "/home/a/z", in: root)
    XCTAssertEqual(second.protectedBranches, ["trunk"])
    XCTAssertEqual(second.checks, ["make test"])
    XCTAssertNil(second.remote)
    for (path, root) in [("/home/a/unlisted", root), ("/home/a/z", other), ("/home/a/z", nil)] {
      XCTAssertEqual(configuration.settings(ofRepositoryAt: path, in: root), .init())
    }
  }

  func testABranchIsProtectedByAnyWorkspaceThatListsItsRepository() {
    let configuration = LogbookConfiguration(workspaces: [
      .init(name: "all", root: "~/a", protectedBranches: ["develop"], repositories: [.init(name: "b/app"), .init(name: "other")]),
      .init(name: "inner", root: "~/a/b", protectedBranches: ["main"], repositories: [.init(name: "app"), .init(name: "alone")]),
    ])
    let roots = [("all", "/home/a"), ("inner", "/home/a/b")].map { name, path in
      WorkspaceRoot(id: name, path: path, name: name, addedAt: Date(timeIntervalSince1970: 0))
    }
    let isProtected = { (path: String) in
      ["develop", "main", "work"].filter { configuration.isProtected($0, ofRepositoryAt: path, in: roots) }
    }
    XCTAssertEqual(isProtected("/home/a/b/app"), ["develop", "main"])
    XCTAssertEqual(isProtected("/home/a/other"), ["develop"])
    XCTAssertEqual(isProtected("/home/a/b/alone"), ["main"], "Only the workspace that lists it counts")
    XCTAssertEqual(isProtected("/home/a/b/unlisted"), ["develop", "main"], "It has the defaults of the workspaces it is in")
    XCTAssertEqual(isProtected("/home/elsewhere"), [])
  }

  func testEachRepositoryHasAPlaceOfItsOwnInASharedFolderForWorktrees() {
    let root = WorkspaceRoot(id: "1", path: "/home/a", name: "a", addedAt: Date(timeIntervalSince1970: 0))
    for (folder, worktrees, full) in [
      ("/trees", "/trees/x/app", "/trees/x/app"), ("/trees/", "/trees/x/app", "/trees/x/app"), ("trees", "trees", "/home/a/x/app/trees"),
      ("~/trees", "~/trees/x/app", LogbookConfiguration.expandedPath("~/trees/x/app")), (nil, nil, "/home/a/x/app/.worktrees"),
    ] as [(String?, String?, String)] {
      let configuration = LogbookConfiguration(workspaces: [
        .init(name: "a", root: "~/a", worktrees: folder, repositories: [.init(name: "x/app")])
      ])
      let settings = configuration.settings(ofRepositoryAt: "/home/a/x/app", in: root)
      XCTAssertEqual(settings.worktrees, worktrees)
      XCTAssertEqual(settings.worktreeFolder(ofRepositoryAt: "/home/a/x/app"), full)
    }
  }

  func testAStarProtectsEveryBranchThatFits() {
    let root = WorkspaceRoot(id: "1", path: "/home/a", name: "a", addedAt: Date(timeIntervalSince1970: 0))
    for (pattern, expected) in [
      ("release/*", ["release/1", "release/1/fix"]), ("*", ["main", "release/1", "release/1/fix", "release", "fix", "fi"]),
      ("*/1*", ["release/1", "release/1/fix"]), ("r*/fix", ["release/1/fix"]), ("fi*ix", []), ("re*ea*1", ["release/1"]),
      ("release", ["release"]), ("Release/*", []),
    ] {
      let configuration = LogbookConfiguration(workspaces: [
        .init(name: "a", root: "~/a", protectedBranches: [pattern], repositories: [.init(name: "app")])
      ])
      let protected = ["main", "release/1", "release/1/fix", "release", "fix", "fi"].filter {
        configuration.isProtected($0, ofRepositoryAt: "/home/a/app", in: [root])
      }
      XCTAssertEqual(protected, expected, pattern)
    }
  }

  func testSaysWhichRemoteEachRepositoryShouldHave() {
    var workspace = LogbookConfiguration.Workspace(
      name: "a", root: "~/a", remote: "h:{name}",
      repositories: [.init(name: "x/y"), .init(name: "own", remote: .address("h:mine")), .init(name: "z", remote: .noRemote)])
    let root = WorkspaceRoot(id: "1", path: "/home/a", name: "a", addedAt: Date(timeIntervalSince1970: 0))
    XCTAssertEqual(
      LogbookConfiguration(workspaces: [workspace]).remotes(in: root),
      [
        "/home/a/x/y": .init(remote: .address("h:x/y"), isForWorkspace: true),
        "/home/a/own": .init(remote: .address("h:mine"), isForWorkspace: false),
        "/home/a/z": .init(remote: .noRemote, isForWorkspace: false),
      ])
    workspace.remote = nil
    XCTAssertEqual(LogbookConfiguration(workspaces: [workspace]).remotes(in: root).keys.sorted(), ["/home/a/own", "/home/a/z"])
    XCTAssertEqual(LogbookConfiguration().remotes(in: root), [:])
  }

  func testRefusesWhatItCannotReadByLine() {
    let workspace = "version: 1\nworkspaces:\n  - name: a\n    root: ~/a\n"
    let cases: [(String, Int?, String)] = [
      ("workspaces:\n", 1, "“version” is missing"), ("version: 2\n", 1, "reads “version: 1”"),
      ("version: 1\nversion: 1\n", 2, "written twice"), ("version: 1\nworkspace:\n", 2, "“workspace” isn’t a setting"),
      (workspace + "    remote: x\n", 5, "“remote” isn’t a setting"), (workspace + "\trepositories:\n", 5, "not tabs"),
      (workspace + "      extra: 1\n", 5, "isn’t indented"), (workspace + "  - name: a\n    root: ~/b\n", 5, "Two workspaces are named"),
      (workspace + "  - name: b\n    root: ~/c/../a\n", 5, "Two workspaces use the folder"),
      (workspace + "    repositories: [x, x]\n", 5, "listed twice"), (workspace + "    repositories: [../x]\n", 5, "below the workspace"),
      (workspace + "    repositories:\n      - name: x\n        branch: y\n", 7, "“branch” isn’t a setting"),
      (workspace + "    repositories: [x\n", 5, "isn’t closed"), (workspace + "    defaults: {remote: x}\n", 5, "instead of in braces"),
      (workspace + "    defaults:\n      remote: git@host:me/x.git\n", 6, "needs {name}"),
      (workspace + "    defaults:\n      worktrees: ../trees\n", 6, "inside the repository"),
      ("version: 1\nworkspaces:\n  - name: a\n    root: dev\n", 4, "starts with / or ~/"),
      ("version: 1\nworkspaces:\n  - name: a\n    root: /\n", 4, "starts with / or ~/"),
      ("version: 1\nworkspaces:\n  - name: &a x\n    root: ~/a\n", 3, "Anchors"), ("version: \"1\n", 1, "quote isn’t closed"),
      ("version: 1\nworkspaces:\n  - name: a: b\n    root: ~/a\n", 3, "colon and a space"), ("---\nversion: 1\n", 1, "Document markers"),
      ("version: 1\r\nworkspaces:\r\n", 1, "Unix line endings"), ("version: \"\\u0031\"\n", 1, "escape isn’t supported"),
      ("version: 1\nworkspaces: [a]\n", 2, "“name: value” lines"), ("version: [1]\n", 1, "needs one value"),
      (workspace + "    defaults:\n      protected:\n        - name: x\n", 7, "must be a list of text"),
      ("version: 1\nworkspaces:\n  - name: a\tb\n    root: ~/a\n", 3, "Remove the tab"),
      (workspace + "    repositories:\n      - x\t\n", 6, "Remove the tab"),
    ]
    for (text, line, message) in cases {
      XCTAssertThrowsError(try LogbookConfiguration(text: text), text) { error in
        let error = error as? ConfigurationError
        XCTAssertEqual(error?.line, line, text)
        XCTAssertTrue(error?.message.contains(message) == true, "\(text)\n\(error?.message ?? "no message")")
      }
    }
  }

  func testEditsTouchOnlyTheirOwnLines() throws {
    let cases: [(ConfigurationEdit, [String], [String])] = [
      (.setWorkspace("personal", .root("/srv/mine")), ["    root: ~/dev/personal  # the big one"], ["    root: /srv/mine  # the big one"]),
      (.setWorkspace("personal", .root("~")), ["    root: ~/dev/personal  # the big one"], ["    root: \"~\"  # the big one"]),
      (.setWorkspace("personal", .name("home")), ["  - name: personal"], ["  - name: home"]),
      (.setWorkspace("personal", .worktrees(".trees")), [], ["      worktrees: .trees"]),
      (.setWorkspace("personal", .remote(nil)), ["      remote: git@github.com-personal:me/{name}.git"], []),
      (
        .setWorkspace("personal", .protectedBranches(["main", "release"])), ["      protected: [main]"],
        ["      protected: [main, release]"]
      ), (.setWorkspace("work", .remote("git@host:me/{name}")), [], ["    defaults:", "      remote: git@host:me/{name}"]),
      (.renameRepository("scratch", in: "personal", to: "old/scratch"), ["      - scratch"], ["      - old/scratch"]),
      (.renameRepository("bioskop-ios", in: "personal", to: "ios"), ["      - name: bioskop-ios"], ["      - name: ios"]),
      (.addRepositories(["true", "new"], to: "personal"), [], ["      - \"true\"", "      - new"]),
      (.removeRepository("ai-tooling", from: "personal"), ["      - ai-tooling"], []),
      (
        .setRepository("scratch", in: "personal", .remote(.noRemote)), ["      - scratch"],
        ["      - name: scratch", "        remote: none"]
      ), (.setRepository("bioskop-ios", in: "personal", .checks(["make test", "make lint"])), [], ["          - make lint"]),
      (.setRepository("bioskop-ios", in: "personal", .checks([])), ["        checks:", "          - make test"], []),
      (.setRepository("bioskop-ios", in: "personal", .protectedBranches([])), [], ["        protected: []"]),
      (
        .addRepositories(["docs"], to: "work"), ["    repositories: [api, \"web app\"]   # two for now"],
        ["    repositories:   # two for now", "      - api", "      - web app", "      - docs"]
      ),
    ]
    for (edit, removed, added) in cases {
      let changes = try changes(edit)
      XCTAssertEqual(changes.removed, removed, "\(edit)")
      XCTAssertEqual(changes.added, added, "\(edit)")
    }
  }

  func testMovingCarriesTheCommentAndTheOverrides() throws {
    let moved = try edit(sample, .moveRepository("bioskop-ios", from: "personal", to: "work"))
    XCTAssertTrue(
      moved.contains(
        """
              - web app
              # Built by Xcode Cloud, which needs the plain host
              - name: bioskop-ios
                remote: git@github.com:me/bioskop-ios.git
                checks:
                  - make test
        """), moved)
    let reordered = try LogbookConfiguration.editing(sample, with: .moveWorkspace("personal", to: 0))
    XCTAssertEqual(reordered.configuration.workspaces.map(\.name), ["personal", "work"])
    let lines = reordered.text.components(separatedBy: "\n")
    XCTAssertEqual(lines.firstIndex(of: "  # Mine").map { lines[$0 + 1] }, "  - name: personal")
    XCTAssertEqual(lines.firstIndex(of: "  # Day job").map { lines[$0 + 1] }, "  - name: work")
  }

  func testRemovingAnItemTakesTheCommentAboveItAndNoOther() throws {
    let repository = try edit(sample, .removeRepository("bioskop-ios", from: "personal"))
    XCTAssertFalse(repository.contains("# Built by Xcode Cloud"), repository)
    XCTAssertTrue(repository.contains("# Mine"), repository)
    let workspace = try edit(sample, .removeWorkspace("work"))
    XCTAssertFalse(workspace.contains("# Day job"), workspace)
    XCTAssertTrue(workspace.contains("# Mine"), workspace)
    let notes = """
      version: 1
      workspaces:
        - name: a
          root: ~/a
          repositories:
            - name: app
              remote: none
              # checks: [make test]
            # The notes
            - notes
            # - disabled
        - name: b
          root: ~/b

      """
    let withoutNotes = try edit(notes, .removeRepository("notes", from: "a"))
    XCTAssertEqual(withoutNotes, notes.replacingOccurrences(of: "      # The notes\n      - notes\n", with: ""))
    let withoutB = try edit(notes, .removeWorkspace("b"))
    XCTAssertEqual(withoutB, notes.replacingOccurrences(of: "  - name: b\n    root: ~/b\n", with: ""))
  }

  func testACommentUnderAnItemStaysWithIt() throws {
    let text = """
      version: 1
      workspaces:
        - name: a
          root: ~/a
          repositories:
            - name: app
              remote: none

              # checks: [make test]
            # Later
        - name: b
          root: ~/b
          repositories:
            - docs
          # Nothing else yet

      """
    let app = "      - name: app\n        remote: none\n\n        # checks: [make test]\n"
    XCTAssertEqual(try edit(text, .addRepositories(["new"], to: "a")), text.replacingOccurrences(of: app, with: app + "      - new\n"))
    XCTAssertEqual(try edit(text, .removeRepository("app", from: "a")), text.replacingOccurrences(of: app, with: ""))
    let docs = "      - docs\n"
    XCTAssertEqual(
      try edit(text, .moveRepository("app", from: "a", to: "b")),
      text.replacingOccurrences(of: app, with: "").replacingOccurrences(of: docs, with: docs + app))
    let (a, b) = try (XCTUnwrap(text.range(of: "  - name: a")), XCTUnwrap(text.range(of: "  - name: b")))
    let swapped = text[..<a.lowerBound] + text[b.lowerBound...] + text[a.lowerBound..<b.lowerBound]
    XCTAssertEqual(try edit(text, .moveWorkspace("a", to: 1)), String(swapped))
    XCTAssertEqual(try edit(text, .moveWorkspace("b", to: 0)), String(swapped))
  }

  func testACombiningMarkBelongsToTheNameItStarts() throws {
    let names = ["\u{301}a", "\"\u{301}b", "'\u{301}c", "d: \u{301}", "#\u{301}e", "[\u{301}", "f\\\u{301}"]
    var text = "version: 1\nworkspaces:\n  - name: a\n    root: ~/a\n    repositories: [plain]\n"
    text = try edit(text, .addRepositories(names, to: "a"))
    for name in names { text = try edit(text, .setRepository(name, in: "a", .checks([name]))) }
    let repositories = try LogbookConfiguration(text: text).workspaces[0].repositories.dropFirst()
    XCTAssertEqual(repositories.map { Array($0.name.utf8) }, names.map { Array($0.utf8) })
    XCTAssertEqual(repositories.map { $0.checks.map { Array($0.utf8) } }, names.map { [Array($0.utf8)] })
    let left = try LogbookConfiguration(text: try edit(text, .removeRepository(names[0], from: "a"))).workspaces[0].repositories
    XCTAssertEqual(left.map { Array($0.name.utf8) }, (["plain"] + names.dropFirst()).map { Array($0.utf8) })
    // Two spellings of the same letter have different lengths. What comes after the list on its line keeps the one it has.
    let line =
      "version: 1\nworkspaces:\n  - name: a\n    root: ~/a\n    repositories:\n      - name: app\n        checks: [cafe\u{301}, old] # cafe\u{301}\n"
    XCTAssertEqual(
      Array(try edit(line, .setRepository("app", in: "a", .checks(["cafe\u{301}", "new"]))).utf8),
      Array(line.replacingOccurrences(of: "old", with: "new").utf8))
  }

  func testClearingASettingKeepsCommentsOnTheirOwnLines() throws {
    let text = """
      version: 1
      workspaces:
        - name: a
          root: ~/a
          defaults:
            # SSH, because HTTPS asks for a password
            remote: git@host:me/{name}
          repositories:
            - remote: none
              # Short for application
              name: app
              checks:
                # The quick one
                - make lint

      """
    let withoutRemote = try edit(text, .setWorkspace("a", .remote(nil)))
    XCTAssertEqual(withoutRemote, text.replacingOccurrences(of: "      remote: git@host:me/{name}\n", with: ""))
    XCTAssertEqual(
      try edit(withoutRemote, .setWorkspace("a", .worktrees(".trees"))),
      withoutRemote.replacingOccurrences(of: "    defaults:\n", with: "    defaults:\n      worktrees: .trees\n"))
    XCTAssertEqual(
      try edit(text, .setRepository("app", in: "a", .checks([]))),
      text.replacingOccurrences(of: "        checks:\n", with: "").replacingOccurrences(of: "          - make lint\n", with: ""))
    XCTAssertEqual(
      try edit(text, .setRepository("app", in: "a", .remote(nil))),
      text.replacingOccurrences(
        of: "      - remote: none\n        # Short for application\n        name: app\n",
        with: "      # Short for application\n      - name: app\n"))
    let accented = text.replacingOccurrences(of: "# The quick one", with: "#\u{FE0F}\u{20E3} The quick one")
    XCTAssertEqual(
      Array(try edit(accented, .setRepository("app", in: "a", .checks([]))).utf8),
      Array(
        accented.replacingOccurrences(of: "        checks:\n", with: "").replacingOccurrences(of: "          - make lint\n", with: "").utf8)
    )
    let plain = text.replacingOccurrences(of: "      # SSH, because HTTPS asks for a password\n", with: "")
    XCTAssertEqual(
      try edit(plain, .setWorkspace("a", .remote(nil))),
      plain.replacingOccurrences(of: "    defaults:\n      remote: git@host:me/{name}\n", with: ""))
  }

  func testEveryEditSurvivesEveryLayout() throws {
    let layouts = [
      "version: 1\nworkspaces:\n- name: a\n  root: ~/a\n  repositories:\n  - x\n  - name: y\n    remote: none\n- root: ~/b\n  name: b\n",
      "version: 1\nworkspaces:\n  -\n    name: a\n    root: ~/a\n    defaults:\n    repositories: [x, y]\n  - name: b\n    root: ~/b\n    repositories:",
      "version: 1\nworkspaces:\n  - name: 'a'\n    root: \"~/a\"\n    repositories:\n      - remote: none\n        name: x\n      - y\n  - {}\n"
        .replacingOccurrences(of: "  - {}\n", with: "  - name: b\n    root: ~/b\n    repositories: []\n"),
      """
      version: 1
      workspaces:
        - name: a
          root: ~/a
          defaults:
            protected:   # shared
              - main
              # shipped
              - "rel \\"1\\""
          repositories:
            - x
            - name: y
              protected:
                - main
              checks:
                - one
                - two
        - name: b
          root: ~/b

      """,
    ]
    // Each edit is paired with its result, said without the code under test.
    typealias Change = (_ configuration: inout LogbookConfiguration) -> Void
    func workspace(_ name: String, _ change: @escaping (_ workspace: inout LogbookConfiguration.Workspace) -> Void) -> Change {
      { for index in $0.workspaces.indices where $0.workspaces[index].name == name { change(&$0.workspaces[index]) } }
    }
    func repository(_ name: String, _ change: @escaping (_ repository: inout LogbookConfiguration.Repository) -> Void) -> Change {
      workspace("a") { for index in $0.repositories.indices where $0.repositories[index].name == name { change(&$0.repositories[index]) } }
    }
    func moveWorkspace(_ name: String, to position: Int) -> Change {
      {
        let moved = $0.workspaces.filter { $0.name == name }
        $0.workspaces.removeAll { $0.name == name }
        $0.workspaces.insert(contentsOf: moved, at: min(position, $0.workspaces.count))
      }
    }
    func moveRepository(_ name: String) -> Change {
      { configuration in
        let moved = configuration.workspaces.filter { $0.name == "a" }.flatMap(\.repositories).filter { $0.name == name }
        workspace("a") { $0.repositories.removeAll { $0.name == name } }(&configuration)
        workspace("b") { $0.repositories += moved }(&configuration)
      }
    }
    let added = LogbookConfiguration.Workspace(
      name: "c #1", root: "~/c", remote: "h:{name}", worktrees: "t", protectedBranches: ["m"], repositories: [.init(name: "z")])
    let edits: [(edit: ConfigurationEdit, change: Change)] = [
      (.addWorkspace(added), { $0.workspaces.append(added) }), (.removeWorkspace("a"), { $0.workspaces.removeAll { $0.name == "a" } }),
      (.removeWorkspace("b"), { $0.workspaces.removeAll { $0.name == "b" } }), (.moveWorkspace("a", to: 1), moveWorkspace("a", to: 1)),
      (.moveWorkspace("b", to: 0), moveWorkspace("b", to: 0)),
      (.setWorkspace("b", .name("yes: no")), workspace("b") { $0.name = "yes: no" }),
      (.setWorkspace("b", .name("\"q\"\t\\n")), workspace("b") { $0.name = "\"q\"\t\\n" }),
      (.setWorkspace("a", .root("~/moved #1")), workspace("a") { $0.root = "~/moved #1" }),
      (.setWorkspace("a", .remote("h:{name}")), workspace("a") { $0.remote = "h:{name}" }),
      (.setWorkspace("a", .remote(nil)), workspace("a") { $0.remote = nil }),
      (.setWorkspace("a", .worktrees(".trees")), workspace("a") { $0.worktrees = ".trees" }),
      (.setWorkspace("a", .worktrees(nil)), workspace("a") { $0.worktrees = nil }),
      (.setWorkspace("b", .protectedBranches(["a, b", "#c"])), workspace("b") { $0.protectedBranches = ["a, b", "#c"] }),
      (.setWorkspace("a", .protectedBranches(["main"])), workspace("a") { $0.protectedBranches = ["main"] }),
      (.setWorkspace("a", .protectedBranches([])), workspace("a") { $0.protectedBranches = [] }),
      (.setWorkspace("a", .protectedBranches(["trunk"])), workspace("a") { $0.protectedBranches = ["trunk"] }),
      (.addRepositories(["p", "q"], to: "a"), workspace("a") { $0.repositories += [.init(name: "p"), .init(name: "q")] }),
      (.addRepositories(["p"], to: "b"), workspace("b") { $0.repositories.append(.init(name: "p")) }),
      (.removeRepository("x", from: "a"), workspace("a") { $0.repositories.removeAll { $0.name == "x" } }),
      (.removeRepository("y", from: "a"), workspace("a") { $0.repositories.removeAll { $0.name == "y" } }),
      (.moveRepository("x", from: "a", to: "b"), moveRepository("x")), (.moveRepository("y", from: "a", to: "b"), moveRepository("y")),
      (.renameRepository("x", in: "a", to: "n: 1"), repository("x") { $0.name = "n: 1" }),
      (.renameRepository("y", in: "a", to: "m"), repository("y") { $0.name = "m" }),
      (.setRepository("x", in: "a", .remote(nil)), repository("x") { $0.remote = nil }),
      (.setRepository("x", in: "a", .remote(.address("h:x"))), repository("x") { $0.remote = .address("h:x") }),
      (.setRepository("x", in: "a", .protectedBranches(["main"])), repository("x") { $0.protectedBranches = ["main"] }),
      (.setRepository("y", in: "a", .protectedBranches([])), repository("y") { $0.protectedBranches = [] }),
      (.setRepository("y", in: "a", .checks(["say \"hi\"", "a\\b"])), repository("y") { $0.checks = ["say \"hi\"", "a\\b"] }),
      (.setRepository("y", in: "a", .checks(["one"])), repository("y") { $0.checks = ["one"] }),
      (.setRepository("y", in: "a", .checks(["one", "- 2: #"])), repository("y") { $0.checks = ["one", "- 2: #"] }),
    ]
    // The first edit of a pair can remove or rename what the second one names.
    func namesExist(_ edit: ConfigurationEdit, in configuration: LogbookConfiguration) -> Bool {
      func has(_ workspace: String, _ repository: String? = nil) -> Bool {
        configuration.workspaces.contains { found in
          found.name == workspace && (repository.map { name in found.repositories.contains { $0.name == name } } ?? true)
        }
      }
      return switch edit {
      case .addWorkspace: true
      case .removeWorkspace(let name), .moveWorkspace(let name, _), .setWorkspace(let name, _), .addRepositories(_, let name): has(name)
      case .removeRepository(let name, let workspace), .setRepository(let name, let workspace, _),
        .renameRepository(let name, let workspace, _):
        has(workspace, name)
      case .moveRepository(let name, let source, let destination): has(source, name) && has(destination)
      }
    }
    func hasDuplicate(_ configuration: LogbookConfiguration) -> Bool {
      let workspaces = configuration.workspaces
      let lists = [workspaces.map(\.name), workspaces.map(\.root)] + workspaces.map { $0.repositories.map(\.name) }
      return lists.contains { Set($0).count != $0.count }
    }
    for layout in layouts {
      for first in edits {
        var expected = try LogbookConfiguration(text: layout)
        first.change(&expected)
        let result = try LogbookConfiguration.editing(layout, with: first.edit)
        XCTAssertEqual(try LogbookConfiguration(text: result.text), expected, "\(first.edit)\n\(result.text)")
        for second in edits where namesExist(second.edit, in: expected) {
          var both = expected
          second.change(&both)
          let pair = "\(first.edit)\n\(second.edit)\n\(result.text)"
          if hasDuplicate(both) {
            XCTAssertThrowsError(try LogbookConfiguration.editing(result.text, with: second.edit), pair) {
              XCTAssertNotNil(
                $0.localizedDescription.range(of: "listed twice|are named|use the folder", options: .regularExpression), "\(pair)\n\($0)")
            }
          } else {
            XCTAssertEqual(try LogbookConfiguration(text: LogbookConfiguration.editing(result.text, with: second.edit).text), both, pair)
          }
        }
      }
    }
  }

  func testShorteningAListKeepsTheOtherLinesAndTheirComments() throws {
    let head = "version: 1\nworkspaces:\n  - name: a\n    root: ~/a\n    repositories:\n      - name: x\n        protected:"
    func protect(_ text: String, _ branches: [String]) throws -> String {
      try edit(text, .setRepository("x", in: "a", .protectedBranches(branches)))
    }
    let text = head + " # shared\n          - main # trunk\n          - old\n"
    let shorter = try protect(text, ["main"])
    XCTAssertEqual(shorter, head + " # shared\n          - main # trunk\n")
    XCTAssertEqual(try protect(shorter, []), head + " [] # shared\n")
    XCTAssertEqual(try protect(text, ["other"]), head + " # shared\n          - other # trunk\n")
  }

  func testEditsThatMakeAnInvalidFileAreRefused() {
    let cases: [(ConfigurationEdit, String)] = [
      (.setWorkspace("work", .name("personal")), "Two workspaces are named “personal”"),
      (.setWorkspace("work", .root("relative")), "“root” must be a folder"),
      (.setWorkspace("work", .remote("no-placeholder")), "needs {name}"), (.addRepositories(["api"], to: "work"), "“api” is listed twice"),
      (.removeWorkspace("gone"), "“gone” is no longer in the configuration"),
      (.removeRepository("gone", from: "work"), "“gone” is no longer in the workspace “work”"),
      (.renameRepository("api", in: "work", to: "web app"), "“web app” is listed twice"),
    ]
    for (edit, message) in cases {
      XCTAssertThrowsError(try LogbookConfiguration.editing(sample, with: edit), "\(edit)") {
        XCTAssertTrue($0.localizedDescription.contains(message), "\(edit)\n\($0)")
      }
    }
  }

  func testFirstEditStartsTheFileAndKeepsACommentAlreadyThere() throws {
    let added = ConfigurationEdit.addWorkspace(.init(name: "a", root: "~/a", repositories: [.init(name: "x")]))
    XCTAssertEqual(try edit("", added), "version: 1\n\nworkspaces:\n  - name: a\n    root: ~/a\n    repositories:\n      - x\n")
    XCTAssertTrue(try edit("# Mine\n", added).hasPrefix("# Mine\nversion: 1\n"))
    XCTAssertTrue(try edit("# Mine", added).hasPrefix("# Mine\nversion: 1\n"))
  }
}

final class ConfigurationStoreTests: XCTestCase {
  private var directory = URL(fileURLWithPath: "/")
  private var file: URL { directory.appendingPathComponent("config/config.yml") }

  override func setUpWithError() throws {
    directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory.appendingPathComponent("config"), withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

  private func store() -> LogbookStore {
    LogbookStore(runtime: fixtureRuntime, databaseURL: directory.appendingPathComponent("logbook.sqlite3"))
  }

  private func folder(_ name: String) throws -> String {
    let url = directory.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.path
  }

  private func write(_ workspaces: [LogbookConfiguration.Workspace]) throws {
    var text = ""
    for workspace in workspaces { text = try LogbookConfiguration.editing(text, with: .addWorkspace(workspace)).text }
    try Data((text.isEmpty ? LogbookConfiguration.emptyText : text).utf8).write(to: file, options: .atomic)
  }

  func testFileDecidesWorkspacesOrderAndRepositoriesAndKeepsIdentity() throws {
    let (first, second) = (try folder("first"), try folder("second"))
    let store = store()
    let configuration = ConfigurationStore(fileURL: file)
    try write([.init(name: "one", root: first, repositories: [.init(name: "b"), .init(name: "a")]), .init(name: "two", root: second)])
    try configuration.synchronize(store)
    let loaded = try store.listWorkspaces()
    XCTAssertEqual(loaded.map(\.name), ["one", "two"])
    XCTAssertEqual(loaded[0].repositories, [first + "/b", first + "/a"])

    try write([.init(name: "two", root: second), .init(name: "renamed", root: first, repositories: [.init(name: "a")])])
    try configuration.synchronize(store)
    let changed = try store.listWorkspaces()
    XCTAssertEqual(changed.map(\.name), ["two", "renamed"])
    XCTAssertEqual(changed.map(\.id), [loaded[1].id, loaded[0].id])
    XCTAssertEqual(changed[1].repositories, [first + "/a"])
    XCTAssertNotEqual(ScanBasis(loaded), ScanBasis(changed))

    try write([])
    try configuration.synchronize(store)
    XCTAssertEqual(try store.listWorkspaces(), [])
  }

  func testUnusableOrMissingFileKeepsWhatWasLoaded() throws {
    let store = store()
    let configuration = ConfigurationStore(fileURL: file)
    try write([.init(name: "one", root: try folder("first"))])
    try configuration.synchronize(store)
    let loaded = try store.listWorkspaces()
    try Data("version: 1\nworkspaces: nope\n".utf8).write(to: file)
    for _ in 0..<2 { XCTAssertThrowsError(try configuration.synchronize(store)) { XCTAssertEqual(($0 as? ConfigurationError)?.line, 2) } }
    XCTAssertEqual(try store.listWorkspaces(), loaded)
    try Data("# nothing yet\n".utf8).write(to: file)
    XCTAssertThrowsError(try configuration.synchronize(store)) {
      XCTAssertTrue($0.localizedDescription.contains("There is no configuration"))
    }
    try FileManager.default.removeItem(at: file)
    XCTAssertThrowsError(try configuration.synchronize(store)) {
      XCTAssertTrue($0.localizedDescription.contains("There is no configuration"))
    }
    XCTAssertEqual(try store.listWorkspaces(), loaded)
    _ = try configuration.edit(.addWorkspace(.init(name: "again", root: try folder("first"))), of: nil, for: store)
    try configuration.synchronize(store)
    XCTAssertEqual(try store.listWorkspaces().map(\.name), ["again"], "Adding the workspaces again replaces a lost file")
    XCTAssertEqual(try store.listWorkspaces().map(\.id), loaded.map(\.id))
    try FileManager.default.removeItem(at: file)
    let unused = LogbookStore(runtime: fixtureRuntime, databaseURL: directory.appendingPathComponent("unused.sqlite3"))
    XCTAssertNoThrow(try configuration.synchronize(unused), "Having no file is normal until there is a workspace")
  }

  func testFolderThatAppearsLaterIsGrantedThenAndNotBefore() throws {
    let store = store()
    let configuration = ConfigurationStore(fileURL: file)
    let path = directory.appendingPathComponent("later").path
    try write([.init(name: "later", root: path, repositories: [.init(name: "a")])])
    try configuration.synchronize(store)
    let waiting = try XCTUnwrap(store.listWorkspaces().first)
    XCTAssertFalse(waiting.hasStablePath)
    XCTAssertEqual(waiting.path, path)
    _ = try folder("later")
    try configuration.synchronize(store)
    let granted = try XCTUnwrap(store.listWorkspaces().first)
    XCTAssertTrue(granted.hasStablePath)
    XCTAssertEqual(granted.id, waiting.id)
    XCTAssertEqual(granted.repositories, [path + "/a"])
    XCTAssertNotEqual(ScanBasis([waiting]), ScanBasis([granted]))
  }

  func testRepointedLinkDoesNotMoveTheGrant() throws {
    let (first, second) = (try folder("first"), try folder("second"))
    let link = directory.appendingPathComponent("link").path
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: first)
    let store = store()
    try write([.init(name: "linked", root: link)])
    try ConfigurationStore(fileURL: file).synchronize(store)
    try FileManager.default.removeItem(atPath: link)
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: second)
    try ConfigurationStore(fileURL: file).synchronize(store)
    XCTAssertEqual(try store.listWorkspaces().map(\.path), [first])
  }

  func testTwoNamesForOneFolderChangeNothing() throws {
    let first = try folder("first")
    let link = directory.appendingPathComponent("link").path
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: first)
    let store = store()
    XCTAssertThrowsError(try store.apply(LogbookConfiguration(workspaces: [.init(name: "a", root: first), .init(name: "b", root: link)]))) {
      XCTAssertEqual($0.localizedDescription, "“b” uses the same folder as another workspace.")
    }
    XCTAssertEqual(try store.listWorkspaces(), [])
  }

  func testEditNeverOverwritesAChangeMadeElsewhere() throws {
    let configuration = ConfigurationStore(fileURL: file)
    try write([.init(name: "one", root: "~/one")])
    let document = try configuration.read()
    try write([.init(name: "two", root: "~/two")])
    let elsewhere = try configuration.readText()
    XCTAssertThrowsError(try configuration.edit(.removeWorkspace("one"), of: document, for: store())) {
      XCTAssertEqual($0 as? ConfigurationError, .fileChanged)
    }
    XCTAssertThrowsError(try configuration.edit(.addWorkspace(.init(name: "x", root: "~/x")), of: nil, for: store())) {
      XCTAssertEqual($0 as? ConfigurationError, .fileChanged)
    }
    XCTAssertEqual(try configuration.readText(), elsewhere)
  }

  func testWorkspacesStoredByAProcessWithAnOlderFileAreReplaced() throws {
    let store = store()
    let configuration = ConfigurationStore(fileURL: file)
    let older = LogbookConfiguration(workspaces: [.init(name: "older", root: try folder("first"))])
    try write([.init(name: "newer", root: try folder("second"))])
    try configuration.synchronize(store)
    try store.apply(older)
    try configuration.synchronize(store)
    XCTAssertEqual(try store.listWorkspaces().map(\.name), ["newer"])
  }

  func testFileThatIsNotTextIsReportedAndNeverReplaced() throws {
    let configuration = ConfigurationStore(fileURL: file)
    let data = Data([0x76, 0xFF, 0xFE])
    try data.write(to: file)
    XCTAssertThrowsError(try configuration.synchronize(store())) { XCTAssertTrue($0.localizedDescription.contains("isn’t UTF-8 text")) }
    XCTAssertThrowsError(try configuration.update(for: store()) { _ in [.addWorkspace(.init(name: "x", root: "~/x"))] }) {
      XCTAssertTrue($0.localizedDescription.contains("isn’t UTF-8 text"))
    }
    XCTAssertEqual(try Data(contentsOf: file), data)
  }

  func testChangesMadeAtOnceAreAllKept() throws {
    let configuration = ConfigurationStore(fileURL: file)
    let database = store()
    DispatchQueue.concurrentPerform(iterations: 12) { index in
      do { try configuration.update(for: database) { _ in [.addWorkspace(.init(name: "w\(index)", root: "~/w\(index)"))] } } catch {
        XCTFail("\(error)")
      }
    }
    XCTAssertEqual(Set(try XCTUnwrap(try configuration.read()).configuration.workspaces.map(\.name)), Set((0..<12).map { "w\($0)" }))
  }

  func testOnlyOneOfSeveralChangesMadeToOneDocumentIsSaved() throws {
    let configuration = ConfigurationStore(fileURL: file)
    try write([.init(name: "start", root: "~/start")])
    let changes = 4
    // Without the lock, changes that reach the file together overwrite each other often but not every time.
    for round in 0..<25 {
      let document = try configuration.read()
      // All are checked before any is saved, so that they reach the file together.
      let checked = DispatchGroup()
      for _ in 0..<changes { checked.enter() }
      let database = LogbookStore(
        runtime: fixtureRuntime, databaseURL: directory.appendingPathComponent("logbook.sqlite3"),
        testHooks: LogbookStoreTestHooks(connectionCleanup: { _, stage, _ in
          guard stage == .budgetRemoved else { return }
          checked.leave()
          XCTAssertEqual(checked.wait(timeout: .now() + 10), .success)
        }))
      let saved = LockedValues<String>()
      let finished = DispatchGroup()
      for change in 0..<changes {
        DispatchQueue.global().async(group: finished) {
          let name = "\(round)-\(change)"
          do {
            _ = try configuration.edit(.addWorkspace(.init(name: name, root: "~/\(name)")), of: document, for: database)
            saved.append(name)
          } catch { XCTAssertEqual(error as? ConfigurationError, .fileChanged) }
        }
      }
      finished.wait()
      XCTAssertEqual(saved.values.count, 1)
      XCTAssertEqual(try configuration.read()?.configuration.workspaces.last?.name, saved.values.first)
    }
  }

  func testAChangeMadeWhileAnotherIsCheckedIsKept() throws {
    let configuration = ConfigurationStore(fileURL: file)
    try write([.init(name: "one", root: "~/one")])
    let other = store()
    let isFirst = DispatchSemaphore(value: 0)
    isFirst.signal()
    let database = LogbookStore(
      runtime: fixtureRuntime, databaseURL: directory.appendingPathComponent("logbook.sqlite3"),
      testHooks: LogbookStoreTestHooks(connectionPrepared: { _ in
        guard isFirst.wait(timeout: .now()) == .success else { return }
        let isSaved = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
          do { _ = try configuration.edit(.addWorkspace(.init(name: "two", root: "~/two")), of: configuration.read(), for: other) } catch {
            XCTFail("\(error)")
          }
          isSaved.signal()
        }
        XCTAssertEqual(isSaved.wait(timeout: .now() + 5), .success, "A change must not wait for another to be checked")
      }))
    try configuration.update(for: database) { _ in [.addWorkspace(.init(name: "three", root: "~/three"))] }
    XCTAssertEqual(try configuration.read()?.configuration.workspaces.map(\.name), ["one", "two", "three"])
  }

  func testABlankFileIsNotSavedOverWorkspaces() throws {
    let configuration = ConfigurationStore(fileURL: file)
    let store = store()
    _ = try configuration.save("# Mine\n", replacing: nil, for: store)
    try write([.init(name: "one", root: try folder("first"))])
    try configuration.synchronize(store)
    let saved = try XCTUnwrap(configuration.readText())
    XCTAssertThrowsError(try configuration.save("# Mine\n", replacing: saved, for: store)) {
      XCTAssertTrue($0.localizedDescription.contains("leave an empty “workspaces” list"), $0.localizedDescription)
    }
    XCTAssertEqual(try configuration.readText(), saved)
    _ = try configuration.save(LogbookConfiguration.emptyText, replacing: saved, for: store)
    try configuration.synchronize(store)
    XCTAssertEqual(try store.listWorkspaces(), [])
  }

  func testFirstChangeKeepsTheCommentInAFileWithNothingElse() throws {
    let configuration = ConfigurationStore(fileURL: file)
    try Data("# Mine\n".utf8).write(to: file)
    try configuration.update(for: store()) { _ in [.addWorkspace(.init(name: "a", root: "~/a"))] }
    let saved = try XCTUnwrap(try configuration.readText())
    XCTAssertTrue(saved.hasPrefix("# Mine\nversion: 1\n"), saved)
  }

  func testSeveralChangesAreAllSavedOrNone() throws {
    let configuration = ConfigurationStore(fileURL: file)
    try write([.init(name: "one", root: try folder("first"))])
    let saved = try Data(contentsOf: file)
    let added = ConfigurationEdit.addWorkspace(.init(name: "two", root: try folder("second")))
    XCTAssertThrowsError(try configuration.update(for: store()) { _ in [added, .removeWorkspace("gone")] }) {
      XCTAssertEqual($0.localizedDescription, "The workspace “gone” is no longer in the configuration.")
    }
    XCTAssertEqual(try Data(contentsOf: file), saved)
    try configuration.update(for: store()) { _ in [added, .removeWorkspace("one")] }
    XCTAssertEqual(try configuration.read()?.configuration.workspaces.map(\.name), ["two"])
  }

  func testASecondNameForAFolderIsRefusedBeforeItIsSaved() throws {
    let real = try folder("real")
    let link = directory.appendingPathComponent("link").path
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real)
    try write([.init(name: "a", root: real), .init(name: "b", root: try folder("other"))])
    let configuration = ConfigurationStore(fileURL: file)
    let document = try XCTUnwrap(configuration.read())
    XCTAssertThrowsError(try configuration.edit(.setWorkspace("b", .root(link)), of: document, for: store())) {
      XCTAssertEqual($0.localizedDescription, "“b” uses the same folder as another workspace.")
    }
    let typed = document.text.replacingOccurrences(of: try folder("other"), with: link)
    XCTAssertNotEqual(typed, document.text)
    XCTAssertThrowsError(try configuration.save(typed, replacing: document.text, for: store())) {
      XCTAssertEqual($0.localizedDescription, "“b” uses the same folder as another workspace.")
    }
    XCTAssertEqual(try configuration.read(), document)
  }

  func testALinkPointedAtAnotherWorkspaceDoesNotStopOtherChanges() throws {
    let (first, second) = (try folder("first"), try folder("second"))
    let link = directory.appendingPathComponent("link").path
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: first)
    let store = store()
    let configuration = ConfigurationStore(fileURL: file)
    try write([.init(name: "linked", root: link), .init(name: "b", root: second)])
    try configuration.synchronize(store)
    try FileManager.default.removeItem(atPath: link)
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: second)
    try configuration.update(for: store) { _ in [.setWorkspace("b", .name("renamed"))] }
    try configuration.synchronize(store)
    XCTAssertEqual(try store.listWorkspaces().map(\.name), ["linked", "renamed"])
    XCTAssertEqual(try store.listWorkspaces().map(\.path), [first, second])

    let saved = try XCTUnwrap(configuration.readText())
    XCTAssertThrowsError(try configuration.update(for: store) { _ in [.addWorkspace(.init(name: "c", root: first))] }) {
      XCTAssertEqual(
        $0.localizedDescription, "“c” uses the same folder as another workspace.", "The link still stands for the first folder")
    }
    XCTAssertEqual(try configuration.readText(), saved)
    // The correction has to be accepted although the link leads to another folder by now.
    try Data("version: 1\nworkspaces: nope\n".utf8).write(to: file)
    _ = try configuration.save(saved, replacing: "version: 1\nworkspaces: nope\n", for: store)
    XCTAssertEqual(try configuration.readText(), saved, "A file with a mistake can be corrected")
  }

  func testAFileTheStoreRefusesIsNotChangedUntilItIsCorrected() throws {
    let first = try folder("first")
    let link = directory.appendingPathComponent("link").path
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: first)
    let store = store()
    let configuration = ConfigurationStore(fileURL: file)
    try write([.init(name: "a", root: first), .init(name: "c", root: try folder("third"))])
    try configuration.synchronize(store)
    let loaded = try store.listWorkspaces()
    try write([.init(name: "a", root: first), .init(name: "b", root: link), .init(name: "c", root: try folder("third"))])
    let saved = try configuration.readText()
    // Twice, because a refused check must leave nothing behind that changes the next answer.
    for _ in 0..<2 {
      XCTAssertThrowsError(try configuration.update(for: store) { _ in [.removeWorkspace("c")] }) {
        XCTAssertEqual($0.localizedDescription, "“b” uses the same folder as another workspace.")
      }
    }
    XCTAssertEqual(try configuration.readText(), saved)
    XCTAssertEqual(try store.listWorkspaces(), loaded)
    _ = try configuration.edit(.removeWorkspace("b"), of: try configuration.read(), for: store)
    _ = try configuration.edit(.setWorkspace("c", .name("renamed")), of: try configuration.read(), for: store)
    XCTAssertEqual(try store.listWorkspaces(), loaded, "Checking a file before it is saved must not load it")
    try configuration.synchronize(store)
    XCTAssertEqual(try store.listWorkspaces().map(\.name), ["a", "renamed"])
    XCTAssertEqual(try store.listWorkspaces().map(\.id), loaded.map(\.id))
  }

  func testEditKeepsALinkToTheFile() throws {
    let target = directory.appendingPathComponent("dotfiles.yml")
    try Data(LogbookConfiguration.emptyText.utf8).write(to: target)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
    let configuration = ConfigurationStore(fileURL: file)
    _ = try configuration.edit(.addWorkspace(.init(name: "a", root: "~/a")), of: try configuration.read(), for: store())
    XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: file.path), target.path)
    XCTAssertTrue(try String(contentsOf: target, encoding: .utf8).contains("name: a"))
  }

  func testALinkToAFileThatIsGoneIsNotReplaced() throws {
    let target = directory.appendingPathComponent("unmounted/dotfiles.yml")
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
    let configuration = ConfigurationStore(fileURL: file)
    XCTAssertThrowsError(try configuration.edit(.addWorkspace(.init(name: "a", root: "~/a")), of: nil, for: store())) { error in
      XCTAssertTrue(error.localizedDescription.contains("is a link to \(target.path), which isn’t there."), error.localizedDescription)
    }
    XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: file.path), target.path)
  }

  func testScanVisitsListedRepositoriesOnly() throws {
    let root = try folder("root")
    for name in ["listed", "unlisted", "group/nested"] {
      _ = try folder("root/" + name)
      try makeRepository(root + "/" + name)
    }
    _ = try folder("root/plain")
    _ = try folder("root/linked")
    try FileManager.default.createSymbolicLink(atPath: root + "/linked/.git", withDestinationPath: root + "/listed/.git")
    let store = store()
    let names = ["listed", "group/nested", "absent", "plain"]
    try store.apply(LogbookConfiguration(workspaces: [.init(name: "root", root: root, repositories: names.map { .init(name: $0) })]))
    let discovery = GitDiscovery(runtime: fixtureRuntime)
    let scan = discovery.waitForScan(in: try store.listWorkspaces())
    XCTAssertEqual(scan.items.map(\.repositoryName), ["listed", "nested"])
    XCTAssertEqual(scan.diagnostics, ["\(root)/plain is listed in the configuration but isn’t a Git repository."])
    XCTAssertEqual(try discovery.repositories(below: URL(fileURLWithPath: root)), ["group/nested", "listed", "unlisted"])
  }

  func testWalkOffersANameThatStartsWithACombiningMark() throws {
    let root = try folder("root")
    let name = "\u{301}repo"
    _ = try folder("root/group/" + name)
    try makeRepository(root + "/group/" + name)
    let offered = try GitDiscovery(runtime: fixtureRuntime).repositories(below: URL(fileURLWithPath: root))
    XCTAssertEqual(offered.map { Array($0.utf8) }, [Array(("group/" + name).utf8)])
  }

  func testListedRepositoryThatCannotBeOpenedIsReportedUnlikeOneThatIsAbsent() throws {
    let root = try folder("root")
    let elsewhere = try folder("elsewhere")
    try makeRepository(elsewhere)
    try FileManager.default.createSymbolicLink(atPath: root + "/linked", withDestinationPath: elsewhere)
    try Data().write(to: URL(fileURLWithPath: root + "/file"))
    _ = try folder("root/closed/repository")
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: root + "/closed")
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root + "/closed") }
    let store = store()
    let names = ["absent", "file/below", "linked", "closed/repository"]
    try store.apply(LogbookConfiguration(workspaces: [.init(name: "root", root: root, repositories: names.map { .init(name: $0) })]))
    let scan = GitDiscovery(runtime: fixtureRuntime).waitForScan(in: try store.listWorkspaces())
    XCTAssertEqual(scan.items, [])
    XCTAssertEqual(scan.diagnostics.count, 2, "\(scan.diagnostics)")
    for (diagnostic, name) in zip(scan.diagnostics, ["linked", "closed/repository"]) {
      XCTAssertTrue(diagnostic.hasPrefix("Could not open repository \(root)/\(name): "), diagnostic)
    }
  }

  private func makeRepository(_ path: String) throws {
    for arguments in [
      ["init", "-q", "-b", "main"],
      ["-c", "user.name=T", "-c", "user.email=t@example.invalid", "commit", "-q", "--allow-empty", "-m", "first"],
      ["checkout", "-q", "-b", "work"],
    ] {
      let result = try SubprocessCapture(runtime: fixtureRuntime).run(
        executable: URL(fileURLWithPath: "/usr/bin/git"), arguments: ["-C", path] + arguments, timeout: 20)
      XCTAssertEqual(result.status, 0)
    }
  }
}
