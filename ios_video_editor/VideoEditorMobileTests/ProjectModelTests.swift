import XCTest
@testable import VideoEditorMobile

final class ProjectModelTests: XCTestCase {

    private func makeProject(duration: Double = 10.0, source: String = "fake.mov") -> EditorProject {
        let project = EditorProject(sourcePath: source)
        project.videoClips = [VideoClip(sourcePath: source, inPoint: 0, outPoint: duration)]
        return project
    }

    func testTimelineDurationSingleClip() {
        let project = makeProject(duration: 10)
        XCTAssertEqual(project.timelineDuration(), 10)
    }

    func testSplitClipCreatesTwoClips() throws {
        let project = makeProject(duration: 10)
        let clipID = project.videoClips[0].id
        try project.splitClip(id: clipID, atTimelineTime: 4)

        XCTAssertEqual(project.videoClips.count, 2)
        XCTAssertEqual(project.videoClips[0].inPoint, 0)
        XCTAssertEqual(project.videoClips[0].outPoint, 4)
        XCTAssertEqual(project.videoClips[1].inPoint, 4)
        XCTAssertEqual(project.videoClips[1].outPoint, 10)
        XCTAssertEqual(project.timelineDuration(), 10, accuracy: 1e-9)
    }

    func testSplitClipOutOfRangeThrows() {
        let project = makeProject(duration: 10)
        let clipID = project.videoClips[0].id
        XCTAssertThrowsError(try project.splitClip(id: clipID, atTimelineTime: 0))
        XCTAssertThrowsError(try project.splitClip(id: clipID, atTimelineTime: 10))
    }

    func testTrimClipUpdatesInOut() throws {
        let project = makeProject(duration: 10)
        let clipID = project.videoClips[0].id
        try project.trimClip(id: clipID, newIn: 1, newOut: 8)

        XCTAssertEqual(project.videoClips[0].inPoint, 1)
        XCTAssertEqual(project.videoClips[0].outPoint, 8)
        XCTAssertEqual(project.timelineDuration(), 7)
    }

    func testTrimClipInvalidRangeThrows() {
        let project = makeProject(duration: 10)
        let clipID = project.videoClips[0].id
        XCTAssertThrowsError(try project.trimClip(id: clipID, newIn: 9, newOut: 2))
    }

    func testDeleteClip() throws {
        let project = makeProject(duration: 10)
        let clipID = project.videoClips[0].id
        try project.splitClip(id: clipID, atTimelineTime: 4)
        let firstID = project.videoClips[0].id
        try project.deleteClip(id: firstID)

        XCTAssertEqual(project.videoClips.count, 1)
        XCTAssertEqual(project.timelineDuration(), 6)
    }

    func testDeleteMissingClipThrows() {
        let project = makeProject(duration: 10)
        XCTAssertThrowsError(try project.deleteClip(id: "doesnotexist"))
    }

    func testReorderClips() throws {
        let project = makeProject(duration: 10)
        let clipID = project.videoClips[0].id
        try project.splitClip(id: clipID, atTimelineTime: 4)
        let ids = project.videoClips.map(\.id)
        try project.reorderClips(orderedIds: ids.reversed())
        XCTAssertEqual(project.videoClips.map(\.id), ids.reversed())
    }

    func testReorderRejectsMismatchedIds() {
        let project = makeProject(duration: 10)
        XCTAssertThrowsError(try project.reorderClips(orderedIds: ["bogus"]))
    }

    func testAudioClipLifecycle() throws {
        let project = makeProject(duration: 10)
        let clip = project.addAudioClip(path: "voice.m4a", timelineStart: 2, duration: 3, volume: 1.0, name: "voice")

        try project.moveAudioClip(id: clip.id, newTimelineStart: 5)
        XCTAssertEqual(project.audioClips[0].timelineStart, 5)

        try project.setAudioVolume(id: clip.id, volume: 0.5)
        XCTAssertEqual(project.audioClips[0].volume, 0.5)

        try project.removeAudioClip(id: clip.id)
        XCTAssertTrue(project.audioClips.isEmpty)
    }

    func testRemoveMissingAudioClipThrows() {
        let project = makeProject(duration: 10)
        XCTAssertThrowsError(try project.removeAudioClip(id: "nope"))
    }

    func testSerializationRoundtrip() throws {
        let project = makeProject(duration: 10)
        project.addAudioClip(path: "voice.m4a", timelineStart: 1.5, duration: 3, volume: 0.8, name: "voice")

        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        try project.save(to: tempURL)
        let loaded = try EditorProject.load(from: tempURL)

        XCTAssertEqual(loaded.sourcePath, project.sourcePath)
        XCTAssertEqual(loaded.videoClips.count, 1)
        XCTAssertEqual(loaded.videoClips[0].outPoint, 10)
        XCTAssertEqual(loaded.audioClips.count, 1)
        XCTAssertEqual(loaded.audioClips[0].name, "voice")
        XCTAssertEqual(loaded.audioClips[0].volume, 0.8)
    }
}
