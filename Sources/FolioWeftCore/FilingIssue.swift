import Foundation

/// Why a note has no filing suggestion. "Leave it in the Inbox" is an answer and never one of these.
public enum FilingIssue: Error, Equatable, Sendable {
    case noFolders
    case tooManyFolders
    /// Nothing is left without the page citation and links to other notes.
    case noText
    /// The PDF or the list of sources can't be read, so the model isn't asked.
    case unreadableSource
    /// The note, its PDF or the folders are no longer what the model was asked about.
    case changed
    case modelUnavailable
    /// The model used up its room, or the note's words didn't fit into the request.
    case outOfRoom
    case unreadableAnswer
    /// The model named something that was not on offer. Short enough for a line of text and for the log.
    case unknownFolder(String)

    /// Nil for a fault in the app, which says nothing about the note or the model.
    init?(_ error: LocalModelError) {
        switch error {
        case .unavailable: self = .modelUnavailable
        case .invalidResponse: self = .unreadableAnswer
        case .answerCutOff, .contextTooSmall: self = .outOfRoom
        case .invalidRequest: return nil
        }
    }

    /// A model can answer with anything, including a passage of the note or characters that turn a line around.
    /// Quotation marks could end the name early and pass the rest off as a message from the app.
    static func named(_ folder: String) -> Self {
        let words = folder.components(separatedBy: CharacterSet(charactersIn: "\"“”„‟«»")).joined(separator: "'")
            .components(separatedBy: .controlCharacters.union(.whitespacesAndNewlines))
        let name = words.filter { !$0.isEmpty }.joined(separator: " ")
        guard !name.isEmpty else { return .unreadableAnswer }
        var short = "", room = 60
        for character in name {
            // One visible character can consist of any number of accents.
            room -= character.unicodeScalars.count
            guard room >= 0 else { return .unknownFolder(short + "…") }
            short.append(character)
        }
        return .unknownFolder(short)
    }
}

/// The reason as the vault's log keeps it. An enum would make the log unreadable for this version
/// as soon as a later one adds a reason.
public struct RecordedFilingIssue: Codable, Equatable, Sendable {
    let kind: String
    let folder: String?

    init(_ issue: FilingIssue) {
        var folder: String?
        kind = switch issue {
        case .noFolders: "noFolders"
        case .tooManyFolders: "tooManyFolders"
        case .noText: "noText"
        case .unreadableSource: "unreadableSource"
        case .changed: "changed"
        case .modelUnavailable: "modelUnavailable"
        case .outOfRoom: "outOfRoom"
        case .unreadableAnswer: "unreadableAnswer"
        case .unknownFolder: "unknownFolder"
        }
        if case .unknownFolder(let name) = issue { folder = name }
        self.folder = folder
    }

    /// Nil for a reason that a later version added.
    public var issue: FilingIssue? {
        let all: [FilingIssue] = [.noFolders, .tooManyFolders, .noText, .unreadableSource, .changed, .modelUnavailable,
                                  .outOfRoom, .unreadableAnswer] + (folder.map { [.unknownFolder($0)] } ?? [])
        return all.first { Self($0).kind == kind }
    }
}
