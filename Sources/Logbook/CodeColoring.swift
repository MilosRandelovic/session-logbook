import Foundation
import LogbookCore
import SwiftUI

/// What is needed to tell keywords, strings and comments apart in a line of code. It knows nothing of the lines around it, so that a part of
/// a file looks the same as the whole.
struct CodeLanguage: Equatable {
  enum Token: Equatable { case keyword, string, number, comment }

  var lineComments: [String] = []
  /// A comment that starts with the first and ends with the second.
  var blockComment: (start: String, end: String)?
  var quotes = ""
  var keywords: Set<String> = []

  static func == (first: Self, second: Self) -> Bool {
    first.lineComments == second.lineComments && first.blockComment?.start == second.blockComment?.start && first.quotes == second.quotes
      && first.keywords == second.keywords
  }

  /// Nil for a file whose name doesn’t say that it has code.
  init?(path: String) {
    let parts = (path.pathComponents.last ?? path).lowercased().split(separator: ".", omittingEmptySubsequences: false)
    guard let language = parts.count > 1 ? Self.byEnding[String(parts[parts.count - 1])] : Self.byName[String(parts[0])] else { return nil }
    self = language
  }

  private init(lineComments: [String], blockComment: (start: String, end: String)? = nil, quotes: String, keywords: String) {
    self.lineComments = lineComments
    self.blockComment = blockComment
    self.quotes = quotes
    self.keywords = Set(keywords.split(separator: " ").map(String.init))
  }

  private static let block = (start: "/*", end: "*/")
  private static let swift = Self(
    lineComments: ["//"], blockComment: block, quotes: "\"",
    keywords:
      "actor any as associatedtype async await break case catch class continue default defer deinit do else enum extension false fileprivate final for func guard if import in indirect init inout internal is isolated lazy let mutating nil nonisolated open operator override package private protocol public repeat required rethrows return self Self some static struct subscript super switch throw throws true try typealias unowned var weak where while"
  )
  private static let javascript = Self(
    lineComments: ["//"], blockComment: block, quotes: "\"'`",
    keywords:
      "abstract any as async await boolean break case catch class const continue debugger declare default delete do else enum export extends false finally for from function get if implements import in instanceof interface is keyof let namespace never new null number of private protected public readonly return satisfies set static string super switch this throw true try type typeof undefined unknown var void while with yield"
  )
  private static let go = Self(
    lineComments: ["//"], blockComment: block, quotes: "\"'`",
    keywords:
      "any bool break byte case chan const continue default defer else error fallthrough false float64 for func go goto if import int int64 interface map nil package range return select string struct switch true type uint8 var"
  )
  private static let rust = Self(
    lineComments: ["//"], blockComment: block, quotes: "\"",
    keywords:
      "as async await bool break const continue crate dyn else enum extern false fn for i32 i64 if impl in let loop match mod move mut pub ref return self Self static str struct super trait true type u32 u64 u8 unsafe use usize where while"
  )
  private static let c = Self(
    lineComments: ["//"], blockComment: block, quotes: "\"'",
    keywords:
      "auto bool break case catch char class const constexpr continue default delete do double else enum extern false float for goto if inline int long namespace new nullptr operator private protected public return short signed sizeof static struct switch template this throw true try typedef typename union unsigned using virtual void volatile while"
  )
  private static let java = Self(
    lineComments: ["//"], blockComment: block, quotes: "\"'",
    keywords:
      "abstract as boolean break by case catch class companion const continue data default do double else enum extends false final finally float for foreach fun get if implements import in init int interface internal is lateinit long namespace new null object open out override package private protected public readonly record return sealed set static string super suspend switch this throw throws true try using val var virtual void when where while"
  )
  private static let python = Self(
    lineComments: ["#"], quotes: "\"'",
    keywords:
      "False None True and as assert async await break class continue def del elif else except finally for from global if import in is lambda match nonlocal not or pass raise return self try while with yield"
  )
  private static let ruby = Self(
    lineComments: ["#"], quotes: "\"'",
    keywords:
      "alias and begin break case class def do else elsif end ensure false for if in module next nil not or redo rescue retry return self super then true undef unless until when while yield"
  )
  private static let shell = Self(
    lineComments: ["#"], quotes: "\"'",
    keywords:
      "case do done elif else esac exit export fi for function if in local readonly return set shift source then trap unset until while")
  private static let sql = Self(
    lineComments: ["--"], blockComment: block, quotes: "'",
    keywords:
      "ADD ALTER AND AS ASC BEGIN BY CASE COMMIT CREATE DEFAULT DELETE DESC DISTINCT DROP ELSE END EXISTS FROM GROUP HAVING IN INDEX INNER INSERT INTO IS JOIN KEY LEFT LIKE LIMIT NOT NULL ON OR ORDER OUTER PRIMARY REFERENCES RETURNING SELECT SET TABLE THEN UNION UNIQUE UPDATE VALUES VIEW WHEN WHERE WITH"
  )
  private static let settings = Self(lineComments: ["#"], quotes: "\"'", keywords: "true false null yes no on off")
  private static let json = Self(lineComments: [], quotes: "\"", keywords: "true false null")
  private static let markup = Self(lineComments: [], blockComment: ("<!--", "-->"), quotes: "\"", keywords: "")
  private static let css = Self(lineComments: ["//"], blockComment: block, quotes: "\"'", keywords: "")

  private static let byName = ["makefile": shell, "dockerfile": shell, "gemfile": ruby, "rakefile": ruby, "podfile": ruby]
  private static let byEnding: [String: Self] = {
    let endings: [(String, Self)] = [
      ("swift", swift), ("js jsx mjs cjs ts tsx mts cts vue", javascript), ("go", go), ("rs", rust),
      ("c h cc cpp cxx hpp m mm metal ino", c), ("java kt kts cs dart scala groovy gradle", java), ("py pyi", python), ("rb", ruby),
      ("sh bash zsh mk", shell), ("sql", sql), ("yml yaml toml ini conf cfg env properties tf", settings), ("json jsonc", json),
      ("html htm xml svg plist storyboard", markup), ("css scss less", css),
    ]
    return Dictionary(
      uniqueKeysWithValues: endings.flatMap { names, language in names.split(separator: " ").map { (String($0), language) } })
  }()
}

extension CodeLanguage {
  /// What stands out in a line, in its order. Everything else is ordinary text.
  func tokens(in line: String) -> [(range: Range<String.Index>, token: Token)] {
    var tokens: [(range: Range<String.Index>, token: Token)] = []
    var index = line.firstIndex { !$0.isWhitespace } ?? line.endIndex
    // Inside a longer comment, each line usually begins with a star.
    if blockComment?.end == "*/", line[index...].first == "*", line[index...].dropFirst().first.map({ " /*".contains($0) }) ?? true {
      let end = line[index...].range(of: "*/")?.upperBound ?? line.endIndex
      tokens.append((index..<end, .comment))
      index = end
    }
    while index < line.endIndex {
      let rest = line[index...]
      if startsComment(rest, in: line) {
        tokens.append((index..<line.endIndex, .comment))
        break
      }
      let (end, token) = next(in: rest)
      if let token { tokens.append((index..<end, token)) }
      index = end
    }
    return tokens
  }

  /// A number sign is also part of addresses and names, and then has something directly before it.
  private func startsComment(_ rest: Substring, in line: String) -> Bool {
    guard let start = lineComments.first(where: rest.hasPrefix) else { return false }
    guard rest.startIndex > line.startIndex else { return true }
    let previous = line[line.index(before: rest.startIndex)]
    return start == "#" ? previous.isWhitespace : previous != ":"
  }

  private func next(in rest: Substring) -> (end: String.Index, token: Token?) {
    let first = rest[rest.startIndex]
    if let blockComment, rest.hasPrefix(blockComment.start) {
      return (rest.dropFirst(blockComment.start.count).range(of: blockComment.end)?.upperBound ?? rest.endIndex, .comment)
    }
    if quotes.contains(first) { return (end(ofTextIn: rest, quote: first), .string) }
    let word = rest.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
    guard !word.isEmpty else { return (rest.index(after: rest.startIndex), nil) }
    guard first.isNumber else { return (word.endIndex, keywords.contains(String(word)) ? .keyword : nil) }
    let number = rest.prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." }
    return (number.endIndex, .number)
  }

  private func end(ofTextIn rest: Substring, quote: Character) -> String.Index {
    var index = rest.index(after: rest.startIndex)
    while index < rest.endIndex, rest[index] != quote {
      index = rest.index(index, offsetBy: rest[index] == "\\" ? 2 : 1, limitedBy: rest.endIndex) ?? rest.endIndex
    }
    return index < rest.endIndex ? rest.index(after: index) : rest.endIndex
  }
}

private extension CodeLanguage.Token {
  var color: Color {
    switch self {
    case .keyword: .purple
    case .string: .brown
    case .number: .blue
    case .comment: .secondary
    }
  }
}

extension EnvironmentValues {
  /// Marked wherever it is shown. Nil while nothing is looked for.
  @Entry var searchedText: String?
}

extension AttributedString {
  init(code: String, in language: CodeLanguage?) {
    self.init(code)
    for (range, token) in language?.tokens(in: code) ?? [] {
      if let range = Range(range, in: self) { self[range].foregroundColor = token.color }
    }
  }

  /// Marks every place that has the text, in upper or lower case.
  func marking(_ text: String?) -> AttributedString {
    guard let text, !text.isEmpty else { return self }
    var (marked, start) = (self, startIndex)
    while let range = marked[start...].range(of: text, options: [.caseInsensitive, .literal]) {
      marked[range].backgroundColor = .orange.opacity(0.3)
      start = range.upperBound
    }
    return marked
  }
}

/// A line of text in which what is looked for is marked.
struct MarkedText: View {
  let text: String
  var language: CodeLanguage?
  @Environment(\.searchedText) private var searchedText

  var body: some View {
    // A text without anything in it has no height.
    Text(text.isEmpty ? AttributedString(" ") : AttributedString(code: text, in: language).marking(searchedText))
  }
}
