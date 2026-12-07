import CSQLite
import Foundation
import XCTest

@testable import LogbookCore

final class LegacyPathAndSQLiteBoundaryTests: XCTestCase {
  func testStoredIdentityUsesBinaryEqualityForEveryColumn() {
    let composed = "caf\u{E9}"
    let decomposed = "cafe\u{301}"
    let original = LogbookStore.StoredIdentity(sessionID: composed, repositoryPath: "/metadata/\(composed)", branch: composed)
    let identical = LogbookStore.StoredIdentity(
      sessionID: String(decoding: composed.utf8, as: UTF8.self),
      repositoryPath: String(decoding: original.repositoryPath.utf8, as: UTF8.self), branch: String(decoding: composed.utf8, as: UTF8.self))
    XCTAssertTrue(original == identical)
    XCTAssertTrue(identical == original)
    let variants: [(column: String, identity: LogbookStore.StoredIdentity)] = [
      ("sessionID", .init(sessionID: decomposed, repositoryPath: original.repositoryPath, branch: original.branch)),
      ("repositoryPath", .init(sessionID: original.sessionID, repositoryPath: "/metadata/\(decomposed)", branch: original.branch)),
      ("branch", .init(sessionID: original.sessionID, repositoryPath: original.repositoryPath, branch: decomposed)),
    ]
    for variant in variants {
      XCTAssertFalse(original == variant.identity, variant.column)
      XCTAssertFalse(variant.identity == original, variant.column)
    }
  }

  func testByteDistinctUnicodeBranchAndSessionIdentitiesSurviveRegistrationSelectionAndLegacyUpgrades() throws {
    for version in [0, 1, 2] {
      for selectedBeforeUpgrade in version == 2 ? [false] : [false, true] {
        let fixture = try makeLegacyIdentityFixture(version: min(version, 1))
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let clock = TestDateProvider(Date(timeIntervalSince1970: 1_000))
        let store = LogbookStore(runtime: fixtureRuntime.replacingNow(clock.callAsFunction), databaseURL: fixture.store.databaseURL)
        if version == 2 { try store.prepare() }
        if selectedBeforeUpgrade {
          try runSQLite(
            databaseURL: store.databaseURL,
            sql: "INSERT INTO workspaces (id, path, name, added_at) VALUES ('selected', '\(fixture.selected.path)', 'Selected', 1);")
        }
        let composed = "caf\u{E9}"
        let decomposed = "cafe\u{301}"
        XCTAssertNotEqual(Array(composed.utf8), Array(decomposed.utf8))
        let identities: [(id: String, session: String, branch: String, repository: String)] = [
          ("branch-composed", "branch-owner", composed, fixture.repository.path),
          ("branch-decomposed", "branch-owner", decomposed, fixture.alias.path),
          ("session-composed", composed, "main", fixture.repository.path), ("session-decomposed", decomposed, "main", fixture.alias.path),
        ]
        for (index, identity) in identities.enumerated() {
          try runSQLite(
            databaseURL: store.databaseURL,
            sql: legacyClaimSQL(
              id: identity.id, session: identity.session, repository: identity.repository, worktree: nil, created: 10 + index,
              updated: 100 + index, heartbeat: 200 + index, summary: identity.id, branch: identity.branch))
        }
        try runSQLite(
          databaseURL: store.databaseURL,
          sql: legacyClaimSQL(
            id: "control-old", session: "control", repository: fixture.repository.path, worktree: nil, created: 2, updated: 100,
            heartbeat: 400, summary: "Old")
            + legacyClaimSQL(
              id: "control-latest", session: "control", repository: fixture.alias.path, worktree: fixture.alias.path, created: 20,
              updated: 200, heartbeat: 50, summary: "Latest"))
        if version > 0 {
          for (index, identity) in identities.enumerated() {
            try runSQLite(
              databaseURL: store.databaseURL, sql: "UPDATE work_items SET harness_activity_at = \(300 + index) WHERE id = '\(identity.id)';"
            )
          }
          try runSQLite(
            databaseURL: store.databaseURL,
            sql: "UPDATE work_items SET harness_activity_at = CASE id WHEN 'control-old' THEN 500 ELSE 250 END WHERE session_id='control';")
        }
        // ASCII IDs are oracle keys: Swift String equality folds these Unicode identity spellings.
        var renewals: [String: Double] = [:]
        func assertRows(selected: Bool) throws {
          let expectedIDs = identities.map(\.id) + (selected ? ["control-latest"] : ["control-old", "control-latest"])
          XCTAssertEqual(Set(try store.list().map(\.id)), Set(expectedIDs))
          for (index, identity) in identities.enumerated() {
            let item = try store.item(id: identity.id)
            XCTAssertEqual(item.id, identity.id)
            XCTAssertEqual(Array(item.sessionID.utf8), Array(identity.session.utf8))
            XCTAssertEqual(Array(item.branch.utf8), Array(identity.branch.utf8))
            let unselectedPath = version == 2 ? identity.repository : URL(fileURLWithPath: identity.repository).standardizedFileURL.path
            let expectedPath = selected ? fixture.repository.path : unselectedPath
            XCTAssertEqual(Array(item.repositoryPath.utf8), Array(expectedPath.utf8))
            XCTAssertEqual(item.createdAt.timeIntervalSince1970, Double(10 + index))
            XCTAssertEqual(item.updatedAt.timeIntervalSince1970, renewals[identity.id] ?? Double(100 + index))
            XCTAssertEqual(item.heartbeatAt.timeIntervalSince1970, renewals[identity.id] ?? Double(200 + index))
            XCTAssertEqual(item.harnessActivityAt?.timeIntervalSince1970, version > 0 ? Double(300 + index) : nil)
            XCTAssertEqual(
              try runSQLite(
                databaseURL: store.databaseURL, sql: "SELECT hex(session_id), hex(branch) FROM work_items WHERE id='\(identity.id)';"),
              "\(identity.session.utf8.map { String(format: "%02X", $0) }.joined())|\(identity.branch.utf8.map { String(format: "%02X", $0) }.joined())\n"
            )
          }
          if selected {
            let control = try store.item(id: "control-latest")
            XCTAssertEqual(control.summary, "Latest")
            XCTAssertEqual(Array(control.repositoryPath.utf8), Array(fixture.repository.path.utf8))
            XCTAssertEqual(control.worktreePath, fixture.repository.path)
            XCTAssertEqual(control.createdAt.timeIntervalSince1970, 2)
            XCTAssertEqual(control.updatedAt.timeIntervalSince1970, 200)
            XCTAssertEqual(control.heartbeatAt.timeIntervalSince1970, 400)
            XCTAssertEqual(control.harnessActivityAt?.timeIntervalSince1970, version > 0 ? 500 : nil)
          }
        }
        for _ in 0..<2 {
          try store.prepare()
          try assertRows(selected: selectedBeforeUpgrade)
        }
        for path in [fixture.selected.path, fixture.alias.path] {
          _ = try store.addWorkspace(path: path)
          try assertRows(selected: true)
        }
        for repetition in 0..<2 {
          for (index, identity) in identities.enumerated() {
            let renewal = Double(1_000 + repetition * 10 + index)
            clock.set(Date(timeIntervalSince1970: renewal))
            let registered = try registerWork(
              in: store, sessionID: identity.session, repositoryPath: repetition == 0 ? fixture.alias.path : fixture.repository.path,
              branch: identity.branch, summary: identity.id)
            XCTAssertEqual(registered.id, identity.id)
            renewals[identity.id] = renewal
            try assertRows(selected: true)
            try store.prepare()
            try assertRows(selected: true)
          }
        }
      }
    }
  }

  func testEligibleIdentityCollisionPreservesMalformedCanonicalAndAliasRowsAcrossLegacyUpgradeSelectionAndRegistration() throws {
    for version in [0, 1] {
      for malformedCanonical in [false, true] {
        for nulWorktree in [false, true] {
          for explicitValidWorktree in [false, true] {
            let fixture = try makeLegacyIdentityFixture(version: version)
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            let store = fixture.store
            let malformedRepository = malformedCanonical ? fixture.repository.path : fixture.alias.path
            let validRepository = malformedCanonical ? fixture.alias.path : fixture.repository.path
            let malformedWorktree = nulWorktree ? malformedRepository + "\0suffix" : "repo"
            let validWorktree = explicitValidWorktree ? validRepository : nil
            try runSQLite(
              databaseURL: store.databaseURL,
              sql: legacyClaimSQL(
                id: "malformed", session: "owner", repository: malformedRepository, worktree: malformedWorktree, created: 1, updated: 900,
                heartbeat: 950, summary: "Malformed\0details")
                + legacyClaimSQL(
                  id: "valid", session: "owner", repository: validRepository, worktree: validWorktree, created: 10, updated: 100,
                  heartbeat: 50, summary: "Valid details")
                + legacyClaimSQL(
                  id: "clock-old", session: "clocks", repository: fixture.repository.path, worktree: nil, created: 2, updated: 100,
                  heartbeat: 400, summary: "Old details")
                + legacyClaimSQL(
                  id: "clock-latest", session: "clocks", repository: fixture.alias.path, worktree: fixture.alias.path, created: 20,
                  updated: 200, heartbeat: 50, summary: "Latest details"))
            if version == 1 {
              try runSQLite(
                databaseURL: store.databaseURL,
                sql: """
                  UPDATE work_items SET theme = 'Literal theme', pr_state = 'open', check_status = 'passing',
                    harness_activity_at = CASE id WHEN 'malformed' THEN 990 WHEN 'valid' THEN 70 WHEN 'clock-old' THEN 500 ELSE 250 END;
                  UPDATE work_items SET theme = \(sqlText(malformedCanonical ? "Literal\0theme" : "")),
                    pr_state = \(nulWorktree ? "NULL" : sqlText(malformedCanonical ? "open" : "")),
                    check_status = \(sqlText(malformedCanonical ? "passing\0details" : "")),
                    harness_activity_at = \(nulWorktree ? "NULL" : "990.125") WHERE id = 'malformed';
                  """)
            }
            let literalBefore = try literalClaimSnapshot(store.databaseURL, id: "malformed", versionOneFields: version == 1)
            try store.prepare()
            XCTAssertEqual(
              try literalClaimSnapshot(store.databaseURL, id: "malformed", versionOneFields: version == 1), literalBefore,
              "First native upgrade must preserve every existing malformed-row column")
            if version == 0 {
              XCTAssertEqual(
                try runSQLite(
                  databaseURL: store.databaseURL,
                  sql:
                    "SELECT hex(theme), pr_state IS NULL, hex(check_status), harness_activity_at IS NULL FROM work_items WHERE id='malformed';"
                ), "556E736F72746564|1|756E6B6E6F776E|1\n", "Added version-zero defaults")
            }
            try store.prepare()
            XCTAssertEqual(try literalClaimSnapshot(store.databaseURL, id: "malformed", versionOneFields: version == 1), literalBefore)
            let malformedBefore = try store.item(id: "malformed")
            XCTAssertEqual(malformedBefore.repositoryPath, malformedRepository)
            XCTAssertEqual(malformedBefore.worktreePath, malformedWorktree)
            XCTAssertEqual(malformedBefore.summary, "Malformed\0details")
            XCTAssertEqual(Set(try store.list().map(\.id)), ["malformed", "valid", "clock-old", "clock-latest"])
            _ = try store.addWorkspace(path: fixture.selected.path)
            _ = try store.addWorkspace(path: fixture.alias.path)
            let valid = try store.item(id: "valid")
            XCTAssertEqual(valid.repositoryPath, fixture.repository.path)
            XCTAssertEqual(valid.worktreePath, explicitValidWorktree ? fixture.repository.path : nil)
            XCTAssertEqual(valid.summary, "Valid details")
            XCTAssertEqual(valid.createdAt.timeIntervalSince1970, 10)
            XCTAssertEqual(valid.updatedAt.timeIntervalSince1970, 100)
            XCTAssertEqual(valid.heartbeatAt.timeIntervalSince1970, 50)
            XCTAssertEqual(valid.harnessActivityAt?.timeIntervalSince1970, version == 1 ? 70 : nil)
            let clocks = try store.item(id: "clock-latest")
            XCTAssertEqual(clocks.repositoryPath, fixture.repository.path)
            XCTAssertEqual(clocks.worktreePath, fixture.repository.path)
            XCTAssertEqual(clocks.summary, "Latest details")
            XCTAssertEqual(clocks.createdAt.timeIntervalSince1970, 2)
            XCTAssertEqual(clocks.updatedAt.timeIntervalSince1970, 200)
            XCTAssertEqual(clocks.heartbeatAt.timeIntervalSince1970, 400)
            XCTAssertEqual(clocks.harnessActivityAt?.timeIntervalSince1970, version == 1 ? 500 : nil)
            XCTAssertEqual(Set(try store.list().map(\.id)), ["malformed", "valid", "clock-latest"])
            _ = try registerWork(in: store, sessionID: "unrelated", repositoryPath: fixture.repository.path, branch: "other")
            for path in [fixture.repository.path, fixture.alias.path] {
              let registered = try registerWork(in: store, sessionID: "owner", repositoryPath: path, branch: "main", summary: "Registered")
              XCTAssertEqual(registered.id, "valid")
              XCTAssertEqual(registered.createdAt.timeIntervalSince1970, 10)
              XCTAssertEqual(registered.heartbeatAt.timeIntervalSince1970, 1_000)
              XCTAssertEqual(registered.harnessActivityAt?.timeIntervalSince1970, version == 1 ? 70 : nil)
              XCTAssertEqual(registered.worktreePath, explicitValidWorktree ? fixture.repository.path : nil)
              XCTAssertEqual(try store.item(id: "malformed"), malformedBefore)
              XCTAssertEqual(try literalClaimSnapshot(store.databaseURL, id: "malformed", versionOneFields: version == 1), literalBefore)
              XCTAssertEqual(try store.item(id: "clock-latest"), clocks)
              try store.prepare()
            }
            XCTAssertEqual(try store.list(sessionID: "owner").count, 2)
            XCTAssertThrowsError(
              try runSQLite(
                databaseURL: store.databaseURL,
                sql: legacyClaimSQL(
                  id: "duplicate-valid", session: "owner", repository: fixture.repository.path, worktree: nil, created: 1, updated: 1,
                  heartbeat: 1, summary: "Duplicate"))
            ) { error in XCTAssertTrue(error.localizedDescription.contains("UNIQUE constraint failed: work_items.session_id")) }
          }
        }
      }
    }
  }

  func testPartialIdentityIndexKeepsEachMalformedPathDistinctAndEnforcesNilAndAbsoluteWorktreeControls() throws {
    for version in [0, 1] {
      let fixture = try makeLegacyIdentityFixture(version: version)
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let store = fixture.store
      for _ in 0..<2 { try store.prepare() }
      let cases: [(repository: String, worktree: String?)] = [
        ("repo", nil), (fixture.repository.path + "\0suffix", nil), (fixture.repository.path, "repo"),
        (fixture.repository.path, fixture.repository.path + "\0suffix"),
      ]
      for (index, paths) in cases.enumerated() {
        for duplicate in 0..<2 {
          let id = "inert-\(index)-\(duplicate)"
          try runSQLite(
            databaseURL: store.databaseURL,
            sql: legacyClaimSQL(
              id: id, session: "inert-\(index)", repository: paths.repository, worktree: paths.worktree, created: 1, updated: duplicate + 2,
              heartbeat: duplicate + 3, summary: "Literal\0\(duplicate)"))
        }
      }
      let before = try store.list()
      XCTAssertEqual(before.count, 8)
      _ = try store.addWorkspace(path: fixture.selected.path)
      _ = try registerWork(in: store, sessionID: "unrelated", repositoryPath: fixture.repository.path, branch: "other")
      for item in before { XCTAssertEqual(try store.item(id: item.id), item) }
      for (index, worktree) in [nil, fixture.repository.path].enumerated() {
        let registered = try registerWork(
          in: store, sessionID: "eligible-\(index)", repositoryPath: fixture.repository.path, branch: "main", worktreePath: worktree)
        XCTAssertEqual(registered.worktreePath, worktree)
        XCTAssertEqual(
          try registerWork(in: store, sessionID: "eligible-\(index)", repositoryPath: fixture.repository.path, branch: "main").id,
          registered.id)
        XCTAssertThrowsError(
          try runSQLite(
            databaseURL: store.databaseURL,
            sql: legacyClaimSQL(
              id: "duplicate-\(index)", session: "eligible-\(index)", repository: fixture.repository.path, worktree: worktree, created: 1,
              updated: 2, heartbeat: 3, summary: "Duplicate"))
        ) { error in XCTAssertTrue(error.localizedDescription.contains("UNIQUE constraint failed: work_items.session_id")) }
      }
      for _ in 0..<2 { try store.prepare() }
      for item in before { XCTAssertEqual(try store.item(id: item.id), item) }
      XCTAssertEqual(try runSQLite(databaseURL: store.databaseURL, sql: "PRAGMA user_version;"), "2\n")
    }
  }

  func testLegacyIdentityUpgradeRollsBackOldIndexRowsAndVersionWhenVersionCommitIsRefused() throws {
    for version in [0, 1] {
      let fixture = try makeLegacyIdentityFixture(version: version)
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let databaseURL = fixture.store.databaseURL
      try runSQLite(
        databaseURL: databaseURL,
        sql: "INSERT INTO workspaces (id, path, name, added_at) VALUES ('selected', '\(fixture.selected.path)', 'Selected', 1);"
          + legacyClaimSQL(
            id: "old", session: "owner", repository: fixture.repository.path, worktree: nil, created: 1, updated: 10, heartbeat: 90,
            summary: "Old")
          + legacyClaimSQL(
            id: "latest", session: "owner", repository: fixture.alias.path, worktree: fixture.alias.path, created: 2, updated: 20,
            heartbeat: 30, summary: "Latest"))
      let old = try literalClaimSnapshot(databaseURL, id: "old")
      let latest = try literalClaimSnapshot(databaseURL, id: "latest")
      let index = try runSQLite(databaseURL: databaseURL, sql: "SELECT sql FROM sqlite_master WHERE name = 'idx_work_identity';")
      let markerEntered = DispatchSemaphore(value: 0)
      let refusing = LogbookStore(
        runtime: fixtureRuntime, databaseURL: databaseURL,
        testHooks: LogbookStoreTestHooks(beforeRawExecution: { database, sql in
          if sql == "PRAGMA user_version = 2" {
            markerEntered.signal()
            XCTAssertEqual(
              sqlite3_set_authorizer(
                database,
                { _, action, first, second, _, _ in
                  if action == SQLITE_PRAGMA, let first, let second, String(cString: first) == "user_version",
                    String(cString: second) == "2"
                  {
                    return SQLITE_DENY
                  }
                  return SQLITE_OK
                }, nil), SQLITE_OK)
          }
        }))
      XCTAssertThrowsError(try refusing.prepare()) { error in XCTAssertEqual(error.localizedDescription, "not authorized") }
      XCTAssertEqual(markerEntered.wait(timeout: .now()), .success)
      XCTAssertEqual(try literalClaimSnapshot(databaseURL, id: "old"), old)
      XCTAssertEqual(try literalClaimSnapshot(databaseURL, id: "latest"), latest)
      XCTAssertEqual(try runSQLite(databaseURL: databaseURL, sql: "SELECT sql FROM sqlite_master WHERE name = 'idx_work_identity';"), index)
      XCTAssertEqual(try runSQLite(databaseURL: databaseURL, sql: "PRAGMA user_version;"), "\(version)\n")
      for _ in 0..<2 { try fixture.store.prepare() }
      XCTAssertEqual(try fixture.store.list().map(\.id), ["latest"])
      XCTAssertEqual(try fixture.store.item(id: "latest").createdAt.timeIntervalSince1970, 1)
      XCTAssertEqual(try fixture.store.item(id: "latest").heartbeatAt.timeIntervalSince1970, 90)
      XCTAssertEqual(try runSQLite(databaseURL: databaseURL, sql: "PRAGMA user_version;"), "2\n")
    }
  }

  func testCurrentSchemaRepairsMissingPartialIndexWithoutUpgradeLeaseOrConvergence() throws {
    let (setup, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    try setup.prepare()
    try runSQLite(databaseURL: setup.databaseURL, sql: "DROP INDEX idx_work_identity;")
    let upgradeEntered = DispatchSemaphore(value: 0)
    let convergenceEntered = DispatchSemaphore(value: 0)
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: setup.databaseURL,
      testHooks: LogbookStoreTestHooks(
        beforeReadStep: { _, kind in if case .items = kind { convergenceEntered.signal() } },
        beforeRawExecution: { _, sql in if sql == "BEGIN IMMEDIATE" { upgradeEntered.signal() } }))
    for _ in 0..<2 { try store.prepare() }
    XCTAssertEqual(upgradeEntered.wait(timeout: .now()), .timedOut)
    XCTAssertEqual(convergenceEntered.wait(timeout: .now()), .timedOut)
    XCTAssertEqual(try runSQLite(databaseURL: store.databaseURL, sql: "PRAGMA user_version;"), "2\n")
    try runSQLite(
      databaseURL: store.databaseURL,
      sql: legacyClaimSQL(
        id: "valid", session: "owner", repository: "/eligible/repo", worktree: nil, created: 1, updated: 2, heartbeat: 3, summary: "Valid"))
    XCTAssertThrowsError(
      try runSQLite(
        databaseURL: store.databaseURL,
        sql: legacyClaimSQL(
          id: "duplicate", session: "owner", repository: "/eligible/repo", worktree: "/eligible/tree", created: 1, updated: 2, heartbeat: 3,
          summary: "Duplicate"))
    ) { error in XCTAssertTrue(error.localizedDescription.contains("UNIQUE constraint failed: work_items.session_id")) }
    for id in ["inert-one", "inert-two"] {
      try runSQLite(
        databaseURL: store.databaseURL,
        sql: legacyClaimSQL(
          id: id, session: "owner", repository: "/eligible/repo", worktree: "relative", created: 1, updated: 2, heartbeat: 3,
          summary: "Inert"))
    }
    XCTAssertEqual(Set(try store.list().map(\.id)), ["valid", "inert-one", "inert-two"])
  }

  func testVersionOneClaimUpgradePreservesFixedAndUnprovenGrantsDuringRootOutage() throws {
    for redirected in [false, true] {
      let fixture = try makeLegacyIdentityFixture(version: 1)
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let store = fixture.store
      try initializeRepository(at: fixture.repository)
      let selectedAlias = fixture.directory.appendingPathComponent("selected-alias")
      try FileManager.default.createSymbolicLink(at: selectedAlias, withDestinationURL: fixture.selected)
      let unproven = fixture.directory.appendingPathComponent("unproven")
      try initializeRepository(at: unproven)
      let unprovenAlias = fixture.directory.appendingPathComponent("unproven-alias")
      try FileManager.default.createSymbolicLink(at: unprovenAlias, withDestinationURL: unproven)
      let control = fixture.directory.appendingPathComponent("control")
      let controlAlias = fixture.directory.appendingPathComponent("control-alias")
      try FileManager.default.createDirectory(at: control, withIntermediateDirectories: true)
      try FileManager.default.createSymbolicLink(at: controlAlias, withDestinationURL: control)
      try runSQLite(
        databaseURL: store.databaseURL,
        sql: """
          CREATE TABLE workspace_aliases (path TEXT PRIMARY KEY, workspace_id TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE);
          INSERT INTO workspaces VALUES
            ('fixed', '\(fixture.selected.path)', 'Fixed literal name', 1.25, 40.125, 7, 0),
            ('unproven', '\(unproven.path)', 'Unproven literal name', 2.5, 50.25, 9, 1),
            ('control', '\(control.path)', 'Control', 3.75, NULL, 11, 0);
          INSERT INTO workspace_aliases VALUES
            ('\(selectedAlias.path)', 'fixed'), ('\(unprovenAlias.path)', 'unproven'), ('\(controlAlias.path)', 'control');
          """
            + legacyClaimSQL(
              id: "fixed-claim", session: "fixed-owner", repository: fixture.repository.path, worktree: nil, created: 1, updated: 10,
              heartbeat: 90, summary: "Fixed")
            + legacyClaimSQL(
              id: "unproven-claim", session: "unproven-owner", repository: unproven.path, worktree: nil, created: 2, updated: 20,
              heartbeat: 30, summary: "Unproven")
            + legacyClaimSQL(
              id: "control-old", session: "control-owner", repository: control.path, worktree: nil, created: 4, updated: 100,
              heartbeat: 400, summary: "Old")
            + legacyClaimSQL(
              id: "control-latest", session: "control-owner", repository: controlAlias.path, worktree: controlAlias.path, created: 20,
              updated: 200, heartbeat: 50, summary: "Latest")
            + "UPDATE work_items SET harness_activity_at = CASE id WHEN 'control-old' THEN 500 WHEN 'control-latest' THEN 250 ELSE NULL END;"
      )
      let grantsSQL = """
        SELECT hex(id), hex(path), hex(name), quote(added_at), quote(last_scanned_at), sort_order, requires_reselection
        FROM workspaces ORDER BY id;
        SELECT hex(path), hex(workspace_id) FROM workspace_aliases ORDER BY path;
        """
      let grantsBefore = try runSQLite(databaseURL: store.databaseURL, sql: grantsSQL)
      XCTAssertEqual(try runSQLite(databaseURL: store.databaseURL, sql: "PRAGMA user_version;"), "1\n")
      XCTAssertEqual(
        try runSQLite(
          databaseURL: store.databaseURL, sql: "SELECT partial FROM pragma_index_list('work_items') WHERE name='idx_work_identity';"), "0\n"
      )
      let retainedRoot = fixture.directory.appendingPathComponent("retained-root")
      try FileManager.default.moveItem(at: fixture.selected, to: retainedRoot)
      if redirected { try FileManager.default.createSymbolicLink(at: fixture.selected, withDestinationURL: unproven) }
      try store.prepare()
      XCTAssertEqual(try runSQLite(databaseURL: store.databaseURL, sql: "PRAGMA user_version;"), "2\n")
      XCTAssertEqual(try runSQLite(databaseURL: store.databaseURL, sql: grantsSQL), grantsBefore, "Claim upgrade must preserve grant bytes")
      let offline = try XCTUnwrap(store.listWorkspaces().first { $0.id == "fixed" })
      XCTAssertFalse(offline.requiresReselection)
      XCTAssertFalse(offline.hasStablePath)
      XCTAssertTrue(
        try store.observeActivity(sessionID: "fixed-owner", harness: "codex", workingDirectory: fixture.repository.path).isEmpty)
      let migrated = try store.item(id: "control-latest")
      XCTAssertEqual(migrated.repositoryPath, control.path)
      XCTAssertEqual(migrated.worktreePath, control.path)
      XCTAssertEqual(migrated.summary, "Latest")
      XCTAssertEqual(migrated.createdAt.timeIntervalSince1970, 4)
      XCTAssertEqual(migrated.heartbeatAt.timeIntervalSince1970, 400)
      XCTAssertEqual(migrated.harnessActivityAt?.timeIntervalSince1970, 500)
      XCTAssertFalse(try store.list().contains { $0.id == "control-old" })
      if redirected { try FileManager.default.removeItem(at: fixture.selected) }
      try FileManager.default.moveItem(at: retainedRoot, to: fixture.selected)
      try store.prepare()
      XCTAssertEqual(try runSQLite(databaseURL: store.databaseURL, sql: grantsSQL), grantsBefore)
      let roots = try store.listWorkspaces()
      let fixed = try XCTUnwrap(roots.first { $0.id == "fixed" })
      XCTAssertTrue(fixed.hasStablePath)
      XCTAssertFalse(fixed.requiresReselection)
      XCTAssertEqual(fixed.aliases, [selectedAlias.path])
      XCTAssertEqual(try store.repositoryPathForLookup(selectedAlias.appendingPathComponent("repo").path), fixture.repository.path)
      XCTAssertEqual(
        try store.observeActivity(
          sessionID: "fixed-owner", harness: "codex", workingDirectory: selectedAlias.appendingPathComponent("repo").path
        ).map(\.id), ["fixed-claim"], "Restoring a fixed root must require no reselection")
      let inert = try XCTUnwrap(roots.first { $0.id == "unproven" })
      XCTAssertTrue(inert.requiresReselection)
      XCTAssertFalse(inert.hasStablePath)
      XCTAssertEqual(inert.aliases, [unprovenAlias.path])
      XCTAssertTrue(try store.observeActivity(sessionID: "unproven-owner", harness: "codex", workingDirectory: unprovenAlias.path).isEmpty)
      XCTAssertNil(try store.item(id: "unproven-claim").harnessActivityAt)
      XCTAssertEqual(try runSQLite(databaseURL: store.databaseURL, sql: grantsSQL), grantsBefore)
    }
  }

  func testVersionZeroInnerSchemaReadHoldsNativeWriteLease() throws { try proveInnerSchemaReadLease(version: 0) }

  func testVersionOneInnerSchemaReadHoldsNativeWriteLease() throws { try proveInnerSchemaReadLease(version: 1) }

  private func proveInnerSchemaReadLease(version: Int) throws {
    let owned = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(owned) }
    let fixture = try makeLegacyIdentityFixture(version: version, temporaryDirectory: owned.url)
    let lease = try NativeWriteLease(fixture.store.databaseURL)
    defer { lease.close() }
    let outerRead = DispatchSemaphore(value: 0)
    outerRead.signal()
    let innerRead = DispatchSemaphore(value: 0)
    let dropObserved = DispatchSemaphore(value: 0)
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: fixture.store.databaseURL,
      testHooks: LogbookStoreTestHooks(
        beforeReadStep: { database, kind in
          guard case .scalar = kind, let statement = sqlite3_next_stmt(database, nil), let sql = sqlite3_sql(statement),
            String(cString: sql) == "PRAGMA user_version"
          else { return }
          if outerRead.wait(timeout: .now()) == .success { return }
          XCTAssertEqual(
            sqlite3_get_autocommit(database), 0, "Inner user_version read must hold a native transaction for version \(version)")
          XCTAssertEqual(lease.begin(), SQLITE_BUSY, "Inner user_version read must hold the native write lease for version \(version)")
          lease.rollback()
          innerRead.signal()
        },
        beforeRawExecution: { _, sql in
          guard sql == "DROP INDEX IF EXISTS idx_work_identity" else { return }
          XCTAssertEqual(innerRead.wait(timeout: .now()), .success, "Leased inner scalar read must precede index drop")
          dropObserved.signal()
        }))
    try store.prepare()
    XCTAssertEqual(dropObserved.wait(timeout: .now()), .success)
    XCTAssertEqual(dropObserved.wait(timeout: .now()), .timedOut)
    XCTAssertEqual(innerRead.wait(timeout: .now()), .timedOut)
    XCTAssertEqual(lease.begin(), SQLITE_OK, "Independent write lease must succeed after upgrade release")
    lease.rollback()
    XCTAssertEqual(try runSQLite(databaseURL: fixture.store.databaseURL, sql: "PRAGMA user_version;"), "2\n")
  }

  func testLegacyUpgradeCreatesPartialIdentityIndexBeforeVersionMarkerAndCommit() throws {
    for version in [0, 1] {
      let fixture = try makeLegacyIdentityFixture(version: version)
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let databaseURL = fixture.store.databaseURL
      let oldIndex = try runSQLite(databaseURL: databaseURL, sql: "SELECT sql FROM sqlite_master WHERE name='idx_work_identity';")
        .trimmingCharacters(in: .newlines)
      let markerEntered = DispatchSemaphore(value: 0)
      let inspected = DispatchSemaphore(value: 0)
      let store = LogbookStore(
        runtime: fixtureRuntime, databaseURL: databaseURL,
        testHooks: LogbookStoreTestHooks(beforeRawExecution: { database, sql in
          let beforeMarker = sql == "PRAGMA user_version = 2"
          let beforeCommit = sql == "COMMIT" && markerEntered.wait(timeout: .now()) == .success
          guard beforeMarker || beforeCommit else { return }
          if beforeMarker { markerEntered.signal() }
          do {
            XCTAssertEqual(sqlite3_get_autocommit(database), 0)
            XCTAssertEqual(
              try Self.nativeScalar(
                database, sql: "SELECT \"unique\" || ':' || partial FROM pragma_index_list('work_items') WHERE name='idx_work_identity'"),
              "1:1", "Leased upgrade must create the partial unique index before \(sql)")
            let indexSQL = try Self.nativeScalar(database, sql: "SELECT sql FROM sqlite_master WHERE name='idx_work_identity'")
            XCTAssertEqual(
              indexSQL?.split(whereSeparator: \.isWhitespace).joined(separator: " "),
              "CREATE UNIQUE INDEX idx_work_identity ON work_items(session_id, repository_path, branch) WHERE substr(repository_path, 1, 1) = '/' AND instr(CAST(repository_path AS BLOB), X'00') = 0 AND (worktree_path IS NULL OR (substr(worktree_path, 1, 1) = '/' AND instr(CAST(worktree_path AS BLOB), X'00') = 0))"
            )
            XCTAssertEqual(try Self.nativeScalar(database, sql: "PRAGMA user_version"), beforeMarker ? "\(version)" : "2")
            var independent: OpaquePointer?
            XCTAssertEqual(sqlite3_open_v2(databaseURL.path, &independent, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil), SQLITE_OK)
            defer { if let independent { XCTAssertEqual(sqlite3_close(independent), SQLITE_OK) } }
            let reader = try XCTUnwrap(independent)
            XCTAssertEqual(try Self.nativeScalar(reader, sql: "PRAGMA user_version"), "\(version)")
            XCTAssertEqual(try Self.nativeScalar(reader, sql: "SELECT sql FROM sqlite_master WHERE name='idx_work_identity'"), oldIndex)
            XCTAssertEqual(
              try Self.nativeScalar(
                reader, sql: "SELECT \"unique\" || ':' || partial FROM pragma_index_list('work_items') WHERE name='idx_work_identity'"),
              "1:0", "Independent connection must still see the committed old full index")
          } catch { XCTFail("Native precommit index inspection failed: \(error)") }
          inspected.signal()
        }))
      try store.prepare()
      XCTAssertEqual(inspected.wait(timeout: .now()), .success)
      XCTAssertEqual(inspected.wait(timeout: .now()), .success)
      XCTAssertEqual(inspected.wait(timeout: .now()), .timedOut)
      XCTAssertEqual(try runSQLite(databaseURL: databaseURL, sql: "PRAGMA user_version;"), "2\n")
    }
  }

  private static func nativeScalar(_ database: OpaquePointer, sql: String) throws -> String? {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      throw LogbookError.database("Native fixture query preparation failed: \(sql)")
    }
    defer { sqlite3_finalize(statement) }
    let result = sqlite3_step(statement)
    if result == SQLITE_DONE { return nil }
    guard result == SQLITE_ROW, let bytes = sqlite3_column_text(statement, 0) else {
      throw LogbookError.database("Native fixture query failed: \(sql), result \(result)")
    }
    return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, 0))), as: UTF8.self)
  }

  private func makeLegacyIdentityFixture(version: Int, temporaryDirectory: URL? = nil) throws -> (
    store: LogbookStore, directory: URL, selected: URL, repository: URL, alias: URL
  ) {
    let temporary = try temporaryDirectory ?? makeTemporaryDirectory(prefix: "EligibleLegacyIdentity")
    let directory = URL(fileURLWithPath: canonicalPath(temporary))
    let selected = directory.appendingPathComponent("selected")
    let repository = selected.appendingPathComponent("repo")
    let alias = selected.appendingPathComponent("alias")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: repository)
    let databaseURL = directory.appendingPathComponent("legacy.sqlite3")
    let versionOneColumns =
      version == 1
      ? ", theme TEXT NOT NULL DEFAULT 'Unsorted', pr_state TEXT, check_status TEXT NOT NULL DEFAULT 'unknown', harness_activity_at REAL"
      : ""
    let versionOneWorkspaceColumns =
      version == 1 ? ", sort_order INTEGER NOT NULL DEFAULT 0, requires_reselection INTEGER NOT NULL DEFAULT 0" : ""
    try runSQLite(
      databaseURL: databaseURL,
      sql: """
        CREATE TABLE work_items (
          id TEXT PRIMARY KEY, session_id TEXT NOT NULL, harness TEXT NOT NULL, repository_path TEXT NOT NULL,
          repository_name TEXT NOT NULL, branch TEXT NOT NULL, summary TEXT NOT NULL, worktree_path TEXT, pr_url TEXT,
          status TEXT NOT NULL, created_at REAL NOT NULL, updated_at REAL NOT NULL, heartbeat_at REAL NOT NULL, closed_at REAL
          \(versionOneColumns)
        );
        CREATE TABLE workspaces (
          id TEXT PRIMARY KEY, path TEXT NOT NULL UNIQUE, name TEXT NOT NULL, added_at REAL NOT NULL, last_scanned_at REAL
          \(versionOneWorkspaceColumns)
        );
        CREATE UNIQUE INDEX idx_work_identity ON work_items(session_id, repository_path, branch);
        PRAGMA user_version = \(version);
        """)
    return (
      LogbookStore(runtime: fixtureRuntime.replacingNow({ Date(timeIntervalSince1970: 1_000) }), databaseURL: databaseURL), directory,
      selected, repository, alias
    )
  }

  private func legacyClaimSQL(
    id: String, session: String, repository: String, worktree: String?, created: Int, updated: Int, heartbeat: Int, summary: String,
    branch: String = "main"
  ) -> String {
    """
    INSERT INTO work_items (id, session_id, harness, repository_path, repository_name, branch, summary,
      worktree_path, pr_url, status, created_at, updated_at, heartbeat_at, closed_at)
    VALUES ('\(id)', \(sqlText(session)), 'codex', \(sqlText(repository)), 'Literal name', \(sqlText(branch)), \(sqlText(summary)),
      \(worktree.map(sqlText) ?? "NULL"), 'https://example.invalid/pull/1', 'waiting', \(created), \(updated), \(heartbeat), NULL);
    """
  }

  private func sqlText(_ value: String) -> String { "CAST(X'\(value.utf8.map { String(format: "%02X", $0) }.joined())' AS TEXT)" }

  private func literalClaimSnapshot(_ databaseURL: URL, id: String, versionOneFields: Bool = false) throws -> String {
    let additionalFields =
      versionOneFields
      ? ", hex(theme), typeof(theme), hex(pr_state), typeof(pr_state), hex(check_status), typeof(check_status), quote(harness_activity_at), typeof(harness_activity_at)"
      : ""
    return try runSQLite(
      databaseURL: databaseURL,
      sql: """
        SELECT hex(id), hex(session_id), hex(harness), hex(repository_path), hex(repository_name), hex(branch), hex(summary),
          hex(worktree_path), worktree_path IS NULL, hex(pr_url), pr_url IS NULL, hex(status),
          quote(created_at), typeof(created_at), quote(updated_at), typeof(updated_at),
          quote(heartbeat_at), typeof(heartbeat_at), quote(closed_at), typeof(closed_at)\(additionalFields)
        FROM work_items WHERE id = '\(id)';
        """)
  }

  func testNULWorktreeCollisionKeepsBothClaimIDsAndDetailsThroughPreparationAndRegistration() throws {
    for operation in ["preparation", "registration"] {
      let (store, directory) = try makeTemporaryStore(now: { Date(timeIntervalSince1970: 100) })
      defer { try? FileManager.default.removeItem(at: directory) }
      let selected = directory.appendingPathComponent("selected")
      let repository = selected.appendingPathComponent("repo")
      let alias = directory.appendingPathComponent("selected-alias")
      try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
      try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: selected)
      _ = try store.addWorkspace(path: alias.path)
      let canonical = try registerWork(in: store, sessionID: "owner", repositoryPath: repository.path, branch: "main", summary: "Canonical")
      let aliasRepository = alias.appendingPathComponent("repo").path
      let nulWorktree = aliasRepository + "\0suffix"
      try runSQLite(
        databaseURL: store.databaseURL,
        sql: """
          INSERT INTO work_items (id, session_id, harness, repository_path, repository_name, theme, branch, summary,
            worktree_path, pr_url, pr_state, check_status, status, created_at, updated_at, heartbeat_at, harness_activity_at)
          VALUES ('nul-alias', 'owner', 'codex', '\(aliasRepository)', 'Alias details', 'Alias theme', 'main', 'NUL worktree details',
            '\(aliasRepository)' || char(0) || 'suffix', 'https://example.invalid/pull/9', 'open', 'passing', 'active', 50, 200, 300, 250);
          """)
      let original = try store.list()
      XCTAssertEqual(Set(original.map(\.id)), [canonical.id, "nul-alias"])
      XCTAssertEqual(original.first { $0.id == "nul-alias" }?.worktreePath, nulWorktree)
      if operation == "preparation" { try runSQLite(databaseURL: store.databaseURL, sql: "PRAGMA user_version = 0;") }
      for _ in 0..<2 {
        if operation == "preparation" {
          try store.prepare()
        } else {
          let registered = try registerWork(
            in: store, sessionID: "owner", repositoryPath: aliasRepository, branch: "main", summary: "Canonical")
          XCTAssertEqual(registered.id, canonical.id)
        }
        XCTAssertEqual(Set(try store.list()), Set(original), operation)
        XCTAssertEqual(
          try runSQLite(databaseURL: store.databaseURL, sql: "SELECT hex(worktree_path) FROM work_items WHERE id = 'nul-alias';"),
          nulWorktree.utf8.map { String(format: "%02X", $0) }.joined() + "\n", operation)
      }
    }
  }

  func testEmbeddedNULSummarySurvivesBothSQLiteBindAndRead() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let summary = "before\0after"
    let registered = try registerWork(in: store, summary: summary)
    XCTAssertEqual(registered.summary, summary)
    XCTAssertEqual(try store.item(id: registered.id).summary, summary)
    XCTAssertEqual(try store.list().first?.summary, summary)
    XCTAssertEqual(try runSQLite(databaseURL: store.databaseURL, sql: "SELECT hex(summary) FROM work_items;"), "6265666F7265006166746572\n")
  }

  func testCheckedBindFailureRollsBackWithoutTruncatingExistingItem() throws {
    let (setup, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let original = try registerWork(in: setup, summary: "Unchanged")
    let limited = LogbookStore(
      runtime: fixtureRuntime, databaseURL: setup.databaseURL,
      testHooks: LogbookStoreTestHooks(connectionPrepared: { database in _ = sqlite3_limit(database, SQLITE_LIMIT_LENGTH, 200) }))
    XCTAssertThrowsError(try limited.update(id: original.id, summary: String(repeating: "x", count: 201))) { error in
      let wrapped = error as NSError
      XCTAssertEqual(wrapped.domain, "SessionLogbook.SQLite")
      XCTAssertEqual(wrapped.code, Int(SQLITE_TOOBIG))
      XCTAssertTrue(wrapped.localizedDescription.hasPrefix("Could not bind database value at parameter 4:"))
      let cause = wrapped.userInfo[NSUnderlyingErrorKey] as? NSError
      XCTAssertEqual(cause?.domain, "SessionLogbook.SQLite")
      XCTAssertEqual(cause?.code, Int(SQLITE_TOOBIG))
      XCTAssertEqual(
        wrapped.localizedDescription, "Could not bind database value at parameter 4: \(cause?.localizedDescription ?? "missing cause")")
    }
    XCTAssertEqual(try setup.item(id: original.id).summary, "Unchanged")
    XCTAssertEqual(try runSQLite(databaseURL: setup.databaseURL, sql: "SELECT length(summary) FROM work_items;"), "9\n")
  }

  func testLegacyMigrationKeepsAmbiguousPathsInertAndConvergesOnlyAuthorizedClaims() throws {
    let directory = try makeTemporaryDirectory(prefix: "LegacyPathMigration")
    defer { try? FileManager.default.removeItem(at: directory) }
    let databaseURL = directory.appendingPathComponent("legacy.sqlite3")
    let selected = directory.appendingPathComponent("selected")
    let repository = selected.appendingPathComponent("repo")
    let alias = selected.appendingPathComponent("alias")
    try initializeRepository(at: repository)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: repository)
    let nulPath = repository.path + "\0suffix"
    try runSQLite(
      databaseURL: databaseURL,
      sql: """
        CREATE TABLE work_items (
          id TEXT PRIMARY KEY, session_id TEXT NOT NULL, harness TEXT NOT NULL, repository_path TEXT NOT NULL,
          repository_name TEXT NOT NULL, branch TEXT NOT NULL, summary TEXT NOT NULL, worktree_path TEXT, pr_url TEXT,
          status TEXT NOT NULL, created_at REAL NOT NULL, updated_at REAL NOT NULL, heartbeat_at REAL NOT NULL, closed_at REAL
        );
        CREATE TABLE workspaces (
          id TEXT PRIMARY KEY, path TEXT NOT NULL UNIQUE, name TEXT NOT NULL, added_at REAL NOT NULL, last_scanned_at REAL
        );
        INSERT INTO workspaces VALUES ('selected', '\(selected.path)', 'Selected', 1, NULL);
        INSERT INTO workspaces VALUES ('nul-root', '\(selected.path)' || char(0) || 'suffix', 'Nul', 2, NULL);
        INSERT INTO work_items VALUES
          ('canonical', 'owner', 'codex', '\(repository.path)', 'repo', 'main', 'Older', NULL, NULL, 'active', 1, 10, 11, NULL),
          ('alias', 'owner', 'codex', '\(alias.path)', 'alias', 'main', 'Latest', NULL, NULL, 'active', 2, 20, 21, NULL),
          ('relative-repo', 'relative', 'codex', 'repo', 'repo', 'main', 'Relative repo', NULL, NULL, 'active', 1, 2, 3, NULL),
          ('relative-worktree', 'relative-worktree', 'codex', '\(repository.path)', 'repo', 'main', 'Relative worktree', 'repo', NULL, 'active', 1, 2, 3, NULL),
          ('nul-one', 'nul-owner-one', 'codex', '\(repository.path)' || char(0) || 'suffix', 'repo', 'main', 'Nul one', NULL, NULL, 'active', 1, 2, 3, NULL),
          ('nul-two', 'nul-owner-two', 'codex', '\(repository.path)' || char(0) || 'suffix', 'repo', 'main', 'Nul two', NULL, NULL, 'active', 1, 3, 4, NULL),
          ('nul-worktree', 'nul-tree', 'codex', '\(repository.path)', 'repo', 'main', 'Nul worktree', '\(repository.path)' || char(0) || 'suffix', NULL, 'active', 1, 2, 3, NULL);
        """)
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: databaseURL)
    for _ in 0..<2 {
      try store.prepare()
      let items = try store.list()
      XCTAssertEqual(items.count, 6)
      XCTAssertEqual(items.first { $0.id == "alias" }?.repositoryPath, canonicalPath(repository))
      XCTAssertEqual(items.first { $0.id == "alias" }?.summary, "Latest")
      XCTAssertNil(items.first { $0.id == "canonical" })
      XCTAssertEqual(items.first { $0.id == "relative-repo" }?.repositoryPath, "repo")
      XCTAssertEqual(items.first { $0.id == "relative-worktree" }?.worktreePath, "repo")
      XCTAssertEqual(items.first { $0.id == "nul-one" }?.repositoryPath, nulPath)
      XCTAssertEqual(items.first { $0.id == "nul-two" }?.repositoryPath, nulPath)
      XCTAssertEqual(items.first { $0.id == "nul-worktree" }?.worktreePath, nulPath)
      let nulWorkspace = try XCTUnwrap(store.listWorkspaces().first { $0.id == "nul-root" })
      XCTAssertEqual(nulWorkspace.path, selected.path + "\0suffix")
      XCTAssertTrue(nulWorkspace.requiresReselection)
      XCTAssertEqual(
        try runSQLite(databaseURL: databaseURL, sql: "SELECT hex(path) FROM workspaces WHERE id = 'nul-root';"),
        (selected.path + "\0suffix").utf8.map { String(format: "%02X", $0) }.joined() + "\n")
    }
    XCTAssertTrue(try store.observeActivity(sessionID: "relative", harness: "codex", workingDirectory: repository.path).isEmpty)
    XCTAssertTrue(try store.observeActivity(sessionID: "relative-worktree", harness: "codex", workingDirectory: repository.path).isEmpty)
    XCTAssertTrue(try store.observeActivity(sessionID: "nul-owner-one", harness: "codex", workingDirectory: repository.path).isEmpty)
    XCTAssertTrue(try store.observeActivity(sessionID: "nul-owner-two", harness: "codex", workingDirectory: repository.path).isEmpty)
    XCTAssertTrue(try store.observeActivity(sessionID: "nul-tree", harness: "codex", workingDirectory: repository.path).isEmpty)
    XCTAssertNil(try store.item(id: "nul-one").harnessActivityAt)
    XCTAssertNil(try store.item(id: "nul-two").harnessActivityAt)
    let valid = try registerWork(in: store, sessionID: "positive", repositoryPath: repository.path, branch: "main")
    XCTAssertEqual(
      try store.observeActivity(sessionID: "positive", harness: "codex", workingDirectory: repository.path).map(\.id), [valid.id])
    XCTAssertEqual(try store.list().count, 7)
    let workspace = try XCTUnwrap(store.listWorkspaces().first { $0.id == "selected" })
    let activityAt = Date(timeIntervalSince1970: 2_000_000_000)
    let discovered = DiscoveredWork(
      workspaceID: workspace.id, repositoryPath: canonicalPath(repository), repositoryName: "repo", branch: "main",
      worktreePath: canonicalPath(repository), lastCommitSubject: "Initial commit", workingTreeActivityAt: activityAt)
    let reconciler = ActivityReconciler()
    let rows = try store.list()
    for id in ["relative-repo", "relative-worktree", "nul-one", "nul-two", "nul-worktree"] {
      XCTAssertFalse(reconciler.claimMatches(try store.item(id: id), discovery: discovered), id)
    }
    XCTAssertTrue(reconciler.claimMatches(valid, discovery: discovered))
    let inferred = reconciler.merge(
      items: rows, discoveries: [discovered], harnessActivity: [], workspaces: [workspace], evaluatedAt: activityAt)
    XCTAssertTrue(
      inferred.filter { ["relative-repo", "relative-worktree", "nul-one", "nul-two", "nul-worktree"].contains($0.id) }.allSatisfy {
        $0.observedActivityAt == nil
      })
    XCTAssertEqual(inferred.first { $0.id == "alias" }?.observedActivityAt, activityAt)
    XCTAssertEqual(inferred.first { $0.id == valid.id }?.observedActivityAt, activityAt)
    XCTAssertNil(
      reconciler.merge(items: [valid], discoveries: [discovered], harnessActivity: [], workspaces: [], evaluatedAt: fixtureRuntime.now())
        .first?.observedActivityAt)
    XCTAssertNil(try store.item(id: "alias").observedActivityAt)
  }

  func testNewRelativeAndNULPathsAreRejectedWithoutChangingClaims() throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    let directory = fixture.url
    let clock = TestDateProvider(Date(timeIntervalSince1970: 100))
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), databaseURL: directory.appendingPathComponent("claims.sqlite3"))
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    _ = try store.addWorkspace(path: directory.path)
    let original = try registerWork(
      in: store, theme: "Original\0theme", repositoryPath: repository.path, branch: "main", summary: "Original\0summary",
      worktreePath: repository.path, pullRequestURL: "https://example.invalid/pull/1", pullRequestState: .draft, checkStatus: .pending)
    let baseline = try literalClaimSnapshot(store.databaseURL, id: original.id, versionOneFields: true)
    clock.set(Date(timeIntervalSince1970: 200))
    func assertRefusal(_ error: Error, expected: String) {
      guard case LogbookError.invalid(let message) = error else { return XCTFail("Expected typed invalid-path refusal, received \(error)") }
      XCTAssertEqual(message, expected)
      XCTAssertEqual(error.localizedDescription, expected)
    }
    for (path, expected) in [
      ("repo", "Path must be absolute"), ("~/synthetic-session-logbook-repo", "Path must be absolute"),
      (repository.path + "\0suffix", "Path must not contain NUL"),
    ] {
      XCTAssertThrowsError(
        try registerWork(
          in: store, theme: "Changed theme", repositoryPath: path, branch: "main", summary: "Changed summary",
          pullRequestURL: "https://example.invalid/pull/2", pullRequestState: .open, checkStatus: .passing)
      ) { error in assertRefusal(error, expected: expected) }
      XCTAssertEqual(try literalClaimSnapshot(store.databaseURL, id: original.id, versionOneFields: true), baseline, "Rejected repository")
      XCTAssertEqual(try store.list().map(\.id), [original.id])
      XCTAssertThrowsError(
        try registerWork(
          in: store, theme: "Changed theme", repositoryPath: repository.path, branch: "main", summary: "Changed summary",
          worktreePath: path, pullRequestURL: "https://example.invalid/pull/2", pullRequestState: .open, checkStatus: .passing)
      ) { error in assertRefusal(error, expected: expected) }
      XCTAssertEqual(try literalClaimSnapshot(store.databaseURL, id: original.id, versionOneFields: true), baseline, "Rejected worktree")
      XCTAssertEqual(try store.list().map(\.id), [original.id])
      XCTAssertThrowsError(try store.repositoryPathForLookup(path)) { error in assertRefusal(error, expected: expected) }
      XCTAssertEqual(try literalClaimSnapshot(store.databaseURL, id: original.id, versionOneFields: true), baseline, "Rejected lookup")
      XCTAssertEqual(try store.list().map(\.id), [original.id])
      XCTAssertThrowsError(try store.observeActivity(sessionID: original.sessionID, harness: "codex", workingDirectory: path)) { error in
        assertRefusal(error, expected: expected)
      }
      XCTAssertEqual(try literalClaimSnapshot(store.databaseURL, id: original.id, versionOneFields: true), baseline, "Rejected hook")
      XCTAssertEqual(try store.list().map(\.id), [original.id])
    }
    XCTAssertEqual(try store.list().map(\.id), [original.id])
    XCTAssertNil(try store.item(id: original.id).harnessActivityAt)
  }

  func testMalformedCallersAndGrantsNeverAuthorizeWorkspaceResolution() throws {
    let directory = try makeTemporaryDirectory(prefix: "MalformedGrants")
    let ownedFixture = try OwnedDirectory.open(path: directory.path)
    defer { removeOwnedDirectoryFixture(ownedFixture) }
    let repository = directory.appendingPathComponent("repo")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    let good = WorkspacePathGrant(lexicalPath: directory.path, canonicalRoot: directory.path)
    let invalid = [
      WorkspacePathGrant(lexicalPath: "relative", canonicalRoot: directory.path),
      WorkspacePathGrant(lexicalPath: directory.path + "\0suffix", canonicalRoot: directory.path),
      WorkspacePathGrant(lexicalPath: directory.path, canonicalRoot: "relative"),
      WorkspacePathGrant(lexicalPath: directory.path, canonicalRoot: directory.path + "\0suffix"),
    ]
    for grant in invalid {
      XCTAssertNil(
        workspacePathResolution(repository.path, grants: [grant]) { _ in
          XCTFail("Malformed grant must not begin realpath: \(grant.lexicalPath), \(grant.canonicalRoot)")
        }.authorizedRoot)
    }
    for caller in ["repo", repository.path + "\0suffix"] {
      XCTAssertNil(
        workspacePathResolution(caller, grants: [good]) { _ in XCTFail("Malformed caller must not begin realpath") }.authorizedRoot)
    }
    let resolution = expectation(description: "Valid grant must begin realpath")
    resolution.assertForOverFulfill = true
    XCTAssertEqual(
      workspacePathResolution(repository.path, grants: [good]) { observedPath in
        XCTAssertEqual(observedPath, repository.standardizedFileURL.path)
        resolution.fulfill()
      }.authorizedRoot, directory.path)
    wait(for: [resolution], timeout: 0)
  }
}
