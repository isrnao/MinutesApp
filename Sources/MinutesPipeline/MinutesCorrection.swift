import Foundation
import MinutesCore
import RegexBuilder

/// 元のファイルと選択範囲を固定し、議事録本文のその一か所だけを変更する。
package struct MinutesCorrection: Sendable, Identifiable {
    package enum Failure: Error { case invalid, changed, writeFailed }
    package let url: URL
    package let body: String
    private let source: Data
    private let suffix: String

    package struct Selection: Identifiable, Sendable {
        package let id = UUID()
        package let original: String
        fileprivate let range: NSRange
        fileprivate let document: UUID
    }
    package let id = UUID()

    private init(url: URL, source: Data) throws(Failure) {
        // UTF-8 の BOM も含めて往復できる文書だけを編集する。
        let text = String(decoding: source, as: UTF8.self)
        guard url.isFileURL, url.pathExtension.lowercased() == "md",
            text.utf8.elementsEqual(source), !text.contains("\0")
        else { throw .invalid }
        let heading = ChoiceOf {
            OutputFolder.transcriptHeading
            OutputFolder.formerTranscriptHeading
        }
        // ほかのエディタが CRLF に変えた議事録も編集するので、`OutputFolder` の区切りとは改行だけ緩く比べる。
        let matches = text.matches(
            of: Regex {
                /\R\R---\R\R/
                heading
                /\R\R/
            })
        guard matches.count <= 1, text.matches(of: heading).count == matches.count else { throw .invalid }
        let end = matches.first?.range.lowerBound ?? text.endIndex
        self.url = url
        self.source = source
        self.body = String(text[..<end])
        self.suffix = String(text[end...])
    }

    @concurrent package static func open(_ url: URL) async throws(Failure) -> Self {
        guard url.isFileURL,
            let properties = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
            properties.isRegularFile == true, properties.isSymbolicLink != true,
            let data = try? Data(contentsOf: url)
        else { throw .invalid }
        return try Self(url: url, source: data)
    }

    package func selection(_ range: NSRange) -> Selection? {
        guard range.location != NSNotFound, range.length > 0, let indices = Range(range, in: body) else { return nil }
        let text = String(body[indices])
        guard !text.contains(where: \.isNewline), !text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return Selection(original: text, range: range, document: id)
    }

    package func suggestion(for selection: Selection, term: String) -> GlossarySuggestion {
        guard selection.document == id, let range = Range(selection.range, in: body) else {
            return GlossarySuggestion(term: term)
        }
        return GlossarySuggestion(
            term: term, before: String(body[..<range.lowerBound].suffix(Tuning.glossaryContext)),
            after: String(body[range.upperBound...].prefix(Tuning.glossaryContext)), original: selection.original)
    }

    @concurrent package func replacing(_ selected: Selection, with term: String) async throws(Failure) -> Self {
        guard selected.document == id, let range = Range(selected.range, in: body),
            !term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !term.contains(where: \.isNewline),
            term != selected.original
        else { throw .invalid }
        let data = Data((body.replacingCharacters(in: range, with: term) + suffix).utf8)
        let updated = try Self(url: url, source: data)
        var error: NSError?
        var failure: Failure?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &error) { target in
            guard target == url, (try? target.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
                (try? Data(contentsOf: target)) == source
            else {
                failure = .changed
                return
            }
            do {
                try data.write(to: target, options: .atomic)
            } catch { failure = .writeFailed }
        }
        if let failure { throw failure }
        if error != nil { throw .writeFailed }
        return updated
    }
}
