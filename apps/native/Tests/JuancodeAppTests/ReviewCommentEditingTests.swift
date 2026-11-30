import Foundation
import Testing
import JuancodeCore
import JuancodeDesktop
@testable import JuancodeApp

@Suite @MainActor struct ReviewCommentEditingTests {
    @Test(arguments: [1, 3, 0])
    func editsAndExplicitDeletionPersist(lineCount: Int) throws {
        let suite = "ReviewCommentEditingTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ReviewDraftStore(defaults: defaults)
        let review = DiffReviewModel(draftStore: store)
        let original = lineCount == 0 ? ReviewComment.general("Original note") : ReviewComment(
            id: "inline", path: "src/main.swift", startLabel: "1", endLabel: "\(lineCount)",
            endKey: "n\(lineCount)", excerpt: ["+line"], text: "Original note",
            startKey: "n1", forGitHub: true)
        review.add(original, to: "review")

        review.edit(original.id, text: "  Updated note\n", in: "review", explicitlySubmitted: true)
        var updated = original
        updated.text = "Updated note"
        #expect(review.comments("review") == [updated])
        #expect(try store.load()["review"]?.comments == [updated])

        // Panel close autosaves; a blank edit must leave the staged note intact.
        review.edit(original.id, text: " \n\t", in: "review")
        #expect(review.comments("review") == [updated])
        #expect(DiffReviewModel(draftStore: store).comments("review") == [updated])

        review.edit(original.id, text: " \n\t", in: "review", explicitlySubmitted: true)
        #expect(review.comments("review").isEmpty)
        #expect(try store.load().isEmpty)
        #expect(DiffReviewModel(draftStore: store).comments("review").isEmpty)
        #expect(!formatReview(review.comments("review"), baseLabel: "test").contains(updated.text))
    }
}
