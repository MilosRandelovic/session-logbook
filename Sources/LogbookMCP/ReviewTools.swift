import Foundation
import LogbookCore

let reviewTools: [ToolDefinition] = [
  ToolDefinition(
    name: "request_review",
    description:
      "Ask the user to review what your claimed branch changes. They see it in the app. Commit first: they review the commits that the default branch does not have. Their comments come to your inbox when it is connected; otherwise read them with read_review when the user says they are done.",
    inputSchema: ObjectSchema(
      properties: [
        "workId": stringProperty,
        "note": PropertySchema(type: "string", description: "What the user should look at, in a sentence or two."),
      ], required: ["workId"])),
  ToolDefinition(
    name: "read_review",
    description:
      "Read the user's review of your claimed branch: whether they are done with it, and every comment with the file, the line and the code it is about. Lines are numbered as they were when the comment was written.",
    inputSchema: ObjectSchema(properties: ["workId": stringProperty], required: ["workId"])),
  ToolDefinition(
    name: "answer_review_comment",
    description:
      "Say what came of a review comment. Pass solved as true once you did what it asks for, with the commit that does it. Pass it as false with a text to answer a question or to say why you disagree. Another answer replaces the one before.",
    inputSchema: ObjectSchema(
      properties: [
        "workId": stringProperty, "commentId": stringProperty, "solved": PropertySchema(type: "boolean"),
        "text": PropertySchema(type: "string", description: "Your answer. Required unless the comment is solved."),
        "commit": PropertySchema(type: "string", description: "Hash of the commit that solves it."),
      ], required: ["workId", "commentId", "solved"])),
  ToolDefinition(
    name: "read_checks",
    description:
      "Read how the checks went that the user ran last in a checkout, with the end of their output. Only the user can run them from the app. Compare head with the current commit: the files can have changed since.",
    inputSchema: ObjectSchema(
      properties: ["checkoutPath": PropertySchema(type: "string", description: "Absolute path of the main checkout or a worktree.")],
      required: ["checkoutPath"])),
]

private struct ReviewPayload: Encodable {
  struct Comment: Encodable {
    let commentId: String
    let path: String
    let line: Int
    let isRemovedLine: Bool
    let code: String
    let text: String
    let sentAt: Date?
    let solved: Bool
    let answer: String?
    let commit: String?

    init(_ comment: ReviewComment) {
      commentId = comment.id
      path = comment.position.path
      line = comment.position.line
      isRemovedLine = comment.position.isRemoved
      code = comment.position.code
      text = comment.text
      sentAt = comment.sentAt
      solved = comment.isSolved
      answer = comment.answer?.text
      commit = comment.answer?.commit
    }
  }

  let workId: String
  let branch: String
  let requestedAt: Date?
  let reviewedAt: Date?
  let note: String?
  let count: Int
  let comments: [Comment]

  init(_ review: WorkReview) {
    workId = review.work.id
    branch = review.work.branch
    requestedAt = review.request?.requestedAt
    reviewedAt = review.request?.reviewedAt
    note = review.request?.note
    count = review.comments.count
    comments = review.comments.map(Comment.init)
  }
}

private struct ChecksPayload: Encodable {
  struct Check: Encodable {
    let command: String
    let state: String
    let exitCode: Int32?
    let problem: String?
    let seconds: Double?
    let output: String
    let isOutputCut: Bool

    init(_ result: CheckRun.Result) {
      command = result.command
      seconds = result.seconds
      // Enough for what went wrong, which is usually said at the end. Agents read no more than a few times this at once.
      let limit = result.hasPassed ? 1_024 : 16 * 1_024
      let isLong = result.output.utf8.count > limit
      output = isLong ? String(decoding: result.output.utf8.suffix(limit), as: UTF8.self) : result.output
      isOutputCut = isLong || result.isCut
      switch result.outcome {
      case .ended(let code): (state, exitCode, problem) = (code == 0 ? "passed" : "failed", code, nil)
      case .stopped: (state, exitCode, problem) = ("stopped", nil, nil)
      case .failed(let reason): (state, exitCode, problem) = ("failed", nil, reason)
      case nil: (state, exitCode, problem) = ("unfinished", nil, nil)
      }
    }
  }

  let checkoutPath: String
  let head: String?
  let changedFiles: Int?
  let startedAt: Date?
  let checks: [Check]
}

extension MCPServer {
  func callReviewTool(id: JSONValue, name: String, arguments: JSONValue?) throws -> Bool {
    switch name {
    case "request_review":
      let arguments = try ToolArguments(arguments, allowedKeys: ["workId", "note"])
      let workID = try arguments.requiredString("workId")
      try store.requestReview(ofWork: workID, note: arguments.optionalString("note"))
      respond(
        id: id,
        result: toolResult(
          summary: "The user sees that you ask for a review. Nobody was interrupted, so it can take a while.",
          payload: ReviewPayload(try store.review(ofWork: workID))))
    case "read_review":
      let arguments = try ToolArguments(arguments, allowedKeys: ["workId"])
      let review = try store.review(ofWork: arguments.requiredString("workId"))
      let open = review.comments.count { !$0.isSolved }
      let summary =
        review.comments.isEmpty
        ? review.request?.isOpen == true ? "The user has not reviewed this yet." : "There are no comments."
        : "\(review.comments.count == 1 ? "There is 1 comment" : "There are \(review.comments.count) comments"). Not solved: \(open)."
      respond(id: id, result: toolResult(summary: summary, payload: ReviewPayload(review)))
    case "answer_review_comment":
      let arguments = try ToolArguments(arguments, allowedKeys: ["workId", "commentId", "solved", "text", "commit"])
      guard let isSolved = try arguments.optionalBool("solved") else { throw LogbookError.invalid("solved is required") }
      let comment = try store.answerComment(
        arguments.requiredString("commentId"), forWork: arguments.requiredString("workId"), text: arguments.optionalString("text"),
        commit: arguments.optionalString("commit"), isSolved: isSolved)
      respond(
        id: id,
        result: toolResult(
          summary: isSolved ? "The user sees the comment as solved." : "The user sees your answer.", payload: ReviewPayload.Comment(comment)
        ))
    case "read_checks":
      let arguments = try ToolArguments(arguments, allowedKeys: ["checkoutPath"])
      let path = try arguments.requiredString("checkoutPath")
      let run = try store.checkRun(in: path)
      let failures = run?.failures.count ?? 0
      let summary =
        run.map { run in
          run.results.contains { $0.outcome == nil }
            ? "The checks have not finished." : failures == 0 ? "All checks passed." : "\(failures) of \(run.results.count) checks failed."
        } ?? "The user has not run any checks here."
      respond(
        id: id,
        result: toolResult(
          summary: summary,
          payload: ChecksPayload(
            checkoutPath: path, head: run?.head, changedFiles: run?.changeCount, startedAt: run?.startedAt,
            checks: run?.results.map(ChecksPayload.Check.init) ?? [])))
    default: return false
    }
    return true
  }
}
