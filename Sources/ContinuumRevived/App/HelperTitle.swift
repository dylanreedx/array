import Foundation
import ContinuumRevivedAgentUI

/// The title rules shared by delegate suggestions, provider hints and the
/// one-shot titler. The brief is the source of the subject and any scoped part.
enum HelperTitle {
    private static let maximumWords = 5
    private static let maximumLength = AgentName.maximumLength

    private static let actions = words(in: """
        add address adjust align analyze annotate apply assess audit backfill benchmark build capture check clean
        clarify close collect compare complete configure confirm consolidate convert correct create cut debug decide
        define deliver deploy deprecate design
        diagnose document draft enable enforce ensure evaluate examine execute expand explain explore export extend
        extract filter finalize find fix focus follow gather generate group handle harden hold identify import implement
        improve index inspect instrument integrate
        investigate isolate join label launch list load log make map measure merge migrate model monitor move name
        narrow normalize open optimize organize outline patch perform pin place plan polish port prepare preserve probe
        profile publish read reconcile record recover reduce refactor refresh register remove rename render repair
        replace report reproduce research reserve resolve restore retire review revise rewrite roll route run sample
        scan secure select separate simplify simulate sort split standardize stabilize stage summarize support switch
        sync test tidy trace track transform translate trim tune unblock unify update upgrade validate verify walk wire write
        """)

    private static let connectors = words(in: """
        a an and are as at by for from how in into is it of on or our than that the their then this through to
        under using was we what when where whether which who why will with without you your
        """)

    private static let genericSubjects = words(in: """
        additional assigned assignment assignments bug bugs changes child code details expected first general given
        helper information instructions issue issues item items later miscellaneous necessary next outstanding
        problem problems provided relevant request requests required remaining result results shard specific step
        steps subsequent task tasks tests unspecified various work
        """)

    private static let scopeWords: [String: String] = [
        "batch": "batch", "batches": "batch", "group": "group", "groups": "group", "part": "part", "parts": "part",
        "phase": "phase", "phases": "phase", "round": "round", "rounds": "round", "section": "section",
        "sections": "section", "shard": "shard", "shards": "shard", "step": "step", "steps": "step",
        "wave": "wave", "waves": "wave",
    ]

    private static let sentenceBoundary = try! NSRegularExpression(pattern: #"[.!?;]+(?=\s|$)|[\r\n]"#)
    private static let headingPrefix = try! NSRegularExpression(pattern: #"^\s*(?:[-*#>]+\s*|\d+\.\s+)"#)
    private static let wordShape = try! NSRegularExpression(pattern:
        #"^(?:\p{L}+(?:[-’']\p{L}+)*|\p{Nd}+(?:[-–]\p{Nd}+)?|[A-Z]{2,}-?\p{Nd}+)$"#)
    private static let tokenEdges = CharacterSet(charactersIn: "\"“”‘’'`*#?!.…,;:()[]{}<>")

    private struct Scope: Equatable {
        let kind: String
        let value: String

        var titleWords: [String] { [kind, value] }
    }

    /// Loose titles from old records can be screened even when the original
    /// task is unavailable. Live candidates also have to match their brief.
    static func isPlausibleTitle(_ candidate: String) -> Bool {
        titleWords(candidate) != nil
    }

    static func validated(_ candidate: String, brief: String, siblingNames: Set<String> = []) -> String? {
        guard let title = titleWords(candidate) else { return nil }
        let name = title.joined(separator: " ")
        guard !siblingNames.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else { return nil }

        let task = taskText(brief)
        if !task.isEmpty {
            let titleScopes = scopes(in: title)
            let briefScope = taskScope(task)
            if let briefScope, !titleScopes.contains(briefScope) { return nil }
            if briefScope == nil, !titleScopes.isEmpty { return nil }

            let titleTerms = title.dropFirst().filter(isSubject).map(subjectKey)
            let briefTerms = Set(taskWords(task).map(subjectKey))
            if !titleTerms.isEmpty, !briefTerms.isEmpty, briefTerms.isDisjoint(with: titleTerms) { return nil }
        }
        return name
    }

    /// Keep the model's input grounded in the same task material as the offline
    /// title. Provider instructions such as reading the repo rules are skipped.
    static func taskText(_ brief: String) -> String {
        let bounded = String(brief.prefix(AgentNameOneShot.maximumPromptLength))
        let separated = sentenceBoundary.stringByReplacingMatches(
            in: bounded, range: NSRange(bounded.startIndex..., in: bounded), withTemplate: "\n")
        return separated.split(whereSeparator: \.isNewline).compactMap { fragment in
            taskSentence(String(fragment).trimmingCharacters(in: .whitespaces))
        }.joined(separator: "\n")
    }

    static func fallback(brief: String, siblingNames: Set<String> = [], ordinal: Int? = nil) -> String? {
        let task = taskText(brief)
        let sentences = task.split(whereSeparator: \.isNewline).map { taskWords(String($0)) }
        let actionIndex = sentences.firstIndex(where: isActionSentence) ?? 0
        guard sentences.indices.contains(actionIndex), sentences[actionIndex].count >= 2 else { return nil }
        let sentence = sentences[actionIndex]

        let startsWithAction = actions.contains(sentence[0].lowercased())
        let action = startsWithAction ? sentence[0] : "Review"
        let scope = taskScope(task)
        var subject = Array(startsWithAction ? sentence.dropFirst() : sentence[...])
        if let scope, let i = scopeStart(in: subject, matching: scope) {
            subject.removeSubrange(i...i + 1)
        }
        while let first = subject.first, connectors.contains(first.lowercased()) { subject.removeFirst() }
        if let conjunction = subject.indices.first(where: { i in
            i > 0 && ["and", "or", "then"].contains(subject[i].lowercased())
                && subject.indices.contains(i + 1) && actions.contains(subject[i + 1].lowercased())
        }) {
            subject.removeSubrange(conjunction...)
        }

        let suffix = scope?.titleWords ?? []
        let taken = Set(siblingNames.map { $0.lowercased() })
        func available(_ words: [String], suffix: [String]) -> String? {
            var subject = Array(words.prefix(maximumWords - 1 - suffix.count))
            while let last = subject.last, connectors.contains(last.lowercased()) { subject.removeLast() }
            while true {
                let candidate = ([action] + subject + suffix).joined(separator: " ")
                if candidate.count <= maximumLength {
                    guard let title = titleWords(candidate), !taken.contains(candidate.lowercased()) else { return nil }
                    return title.joined(separator: " ")
                }
                guard !subject.isEmpty else { return nil }
                subject.removeLast()
            }
        }
        if let name = available(subject, suffix: suffix) { return name }

        // A later part of the same sentence can distinguish two tasks with the
        // same opening words. Keep the action and try that subject before adding
        // a sibling number to an otherwise identical name.
        for i in subject.indices.dropFirst() where isSubject(subject[i]) {
            if let name = available(Array(subject[i...]), suffix: suffix) { return name }
        }
        for detail in sentences.dropFirst(actionIndex + 1) where detail.first?.lowercased() == "focus" {
            let target = detail.dropFirst().drop { connectors.contains($0.lowercased()) }
            if let name = available(Array(target), suffix: suffix) { return name }
        }
        let firstNumber = max(2, ordinal ?? 2)
        for number in firstNumber...(firstNumber + taken.count) {
            if let name = available(subject, suffix: suffix + [String(number)]) { return name }
        }
        return nil
    }

    private static func titleWords(_ candidate: String) -> [String]? {
        guard let name = AgentNameOneShot.sanitizedTitle(candidate, model: nil, role: nil, id: nil),
              name.count <= maximumLength else { return nil }
        let title = name.split(separator: " ").map(String.init)
        guard (2...maximumWords).contains(title.count),
              actions.contains(title[0].lowercased()), title.allSatisfy(isTitleWord),
              let last = title.last, !connectors.contains(last.lowercased()),
              title.dropFirst().contains(where: isSubject) || !scopes(in: title).isEmpty else { return nil }
        if ["and", "or", "then"].contains(title[title.count - 2].lowercased()), actions.contains(last.lowercased()) {
            return nil
        }
        return title
    }

    private static func taskSentence(_ fragment: String) -> String? {
        let range = NSRange(fragment.startIndex..., in: fragment)
        var text = headingPrefix.stringByReplacingMatches(in: fragment, range: range, withTemplate: "")
        let prefixes = ["your assignment is to ", "your task is to ", "assignment:", "objective:", "task:", "goal:",
                        "please ", "you should ", "you will ", "you need to "]
        for prefix in prefixes where text.lowercased().hasPrefix(prefix) {
            text = text.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        }
        let lower = text.lowercased()
        if lower.hasPrefix("you are "), let scope = scopes(in: taskWords(text)).first {
            return scope.titleWords.joined(separator: " ")
        }
        guard !text.isEmpty,
              !["array repo ", "you are ", "you're ", "never ", "do not ", "don't ", "hard rules", "setup:"].contains(where: lower.hasPrefix),
              !(lower.hasPrefix("read ") && ["agents.md", "claude.md", "readme.md"].contains(where: lower.contains)) else { return nil }
        // A role description can carry the action. “You place Hartford source
        // columns …” already supplies a verb and object.
        if lower.hasPrefix("you "), let first = taskWords(String(text.dropFirst(4))).first,
           actions.contains(first.lowercased()) {
            return String(text.dropFirst(4))
        }
        return text
    }

    private static func taskWords(_ text: String) -> [String] {
        return text.split(whereSeparator: \.isWhitespace).compactMap { raw in
            var word = raw.trimmingCharacters(in: tokenEdges)
            if word.contains("/") { word = String(word.split(separator: "/").last ?? "") }
            if let dot = word.lastIndex(of: ".") { word = String(word[..<dot]) }
            return isTitleWord(word) ? word : nil
        }
    }

    private static func isActionSentence(_ sentence: [String]) -> Bool {
        guard let action = sentence.first, actions.contains(action.lowercased()),
              scopes(in: Array(sentence.prefix(2))).isEmpty else { return false }
        return sentence.dropFirst().contains(where: isSubject) || !scopes(in: sentence).isEmpty
    }

    private static func taskScope(_ task: String) -> Scope? {
        let sentences = task.split(whereSeparator: \.isNewline).map { taskWords(String($0)) }
        // Prefer the assignment's scope over a numbered setup or report step.
        let actionScopes = sentences.first(where: isActionSentence).map(scopes(in:)) ?? []
        return actionScopes.first(where: { ["group", "part", "shard"].contains($0.kind) })
            ?? actionScopes.first
            ?? sentences.lazy.flatMap { scopes(in: $0) }.first
    }

    private static func scopeStart(in words: [String], matching scope: Scope) -> Int? {
        words.indices.dropLast().first { i in
            scopeWords[words[i].lowercased()] == scope.kind && words[i + 1].caseInsensitiveCompare(scope.value) == .orderedSame
        }
    }

    private static func scopes(in words: [String]) -> [Scope] {
        zip(words, words.dropFirst()).compactMap { key, value in
            guard let kind = scopeWords[key.lowercased()], let first = value.first,
                  first.isNumber || (value.count == 1 && first.isLetter) else { return nil }
            return Scope(kind: kind, value: value.uppercased())
        }
    }

    private static func isTitleWord(_ word: String) -> Bool {
        wordShape.firstMatch(in: word, range: NSRange(word.startIndex..., in: word)) != nil
    }

    private static func isSubject(_ word: String) -> Bool {
        let lower = word.lowercased()
        return word.contains(where: \.isLetter) && !connectors.contains(lower) && !genericSubjects.contains(lower)
            && scopeWords[lower] == nil
    }

    private static func subjectKey(_ word: String) -> String {
        let lower = word.lowercased()
        return lower.count > 3 && lower.hasSuffix("s") ? String(lower.dropLast()) : lower
    }

    private static func words(in text: String) -> Set<String> {
        Set(text.split(whereSeparator: \.isWhitespace).map(String.init))
    }
}
