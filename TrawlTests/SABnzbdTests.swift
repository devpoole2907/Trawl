import Testing
import Foundation
@testable import Trawl

@Suite("SABnzbd Decoding Tests")
struct SABnzbdDecodingTests {
    private static let decoder = JSONDecoder()

    @Test("SABnzbd scope uses History instead of torrent-only or redundant sections")
    @MainActor
    func sabnzbdScopeSections() {
        #expect(DownloadsTitleDestination.sabQueue.supports(.active))
        #expect(DownloadsTitleDestination.sabQueue.supports(.queue))
        #expect(DownloadsTitleDestination.sabQueue.supports(.history))
        #expect(DownloadsTitleDestination.sabQueue.supports(.issues))
        #expect(!DownloadsTitleDestination.sabQueue.supports(.completed))
        #expect(!DownloadsTitleDestination.sabQueue.supports(.seeding))

        for section in DownloadSection.allCases {
            #expect(DownloadsTitleDestination.downloads.supports(section))
        }
        #expect(!DownloadsTitleDestination.torrents.supports(.history))
        #expect(DownloadsTitleDestination.torrents.supports(.completed))
    }

    @Test("History pagination requests every SABnzbd page after the first")
    func sabnzbdHistoryPageStarts() {
        #expect(SABnzbdServiceManager.historyPageStarts(total: 450, loaded: 200, pageSize: 200) == [200, 400])
        #expect(SABnzbdServiceManager.historyPageStarts(total: 200, loaded: 200, pageSize: 200).isEmpty)
    }

    @Test("Arr history pagination includes the final partial page")
    func arrHistoryPages() {
        #expect(ArrServiceManager.remainingHistoryPages(total: 250, pageSize: 100) == [2, 3])
        #expect(ArrServiceManager.remainingHistoryPages(total: 100, pageSize: 100).isEmpty)
    }

    // MARK: - Queue

    @Test("Queue Envelope Decodes With Mixed Scalar Types")
    func queueEnvelopeDecodesWithMixedScalarTypes() throws {
        let json = """
        {
          "queue": {
            "status": "Downloading",
            "paused": false,
            "paused_all": false,
            "speed": "1.2 M",
            "kbpersec": "1234.5",
            "size": "4.5 GB",
            "sizeleft": "2.1 GB",
            "mb": 4500,
            "mbleft": "2100",
            "timeleft": "0:12:34",
            "noofslots": 2,
            "noofslots_total": "2",
            "start": 0,
            "limit": 200,
            "version": "4.3.0",
            "slots": [
              {
                "nzo_id": "SABnzbd_nzo_abc123",
                "filename": "Some.Release.Name",
                "status": "Downloading",
                "index": 0,
                "priority": "Normal",
                "cat": "tv",
                "script": "none",
                "time_added": 1700000000,
                "timeleft": "0:12:34",
                "percentage": "45.5",
                "mb": "1024",
                "mbleft": "512",
                "mbmissing": 0,
                "size": "1 GB",
                "sizeleft": "512 MB",
                "labels": [],
                "direct_unpack": "3/8"
              }
            ]
          }
        }
        """
        let envelope = try Self.decoder.decode(SABnzbdQueueEnvelope.self, from: Data(json.utf8))
        let queue = envelope.queue

        #expect(queue.status == "Downloading")
        #expect(queue.paused == false)
        #expect(queue.kilobytesPerSecond == 1234.5)
        #expect(queue.megabytesLeft == 2100)
        #expect(queue.noOfSlots == 2)
        #expect(queue.noOfSlotsTotal == 2)
        #expect(queue.slots.count == 1)

        let slot = try #require(queue.slots.first)
        #expect(slot.nzoID == "SABnzbd_nzo_abc123")
        #expect(slot.category == "tv")
        #expect(slot.percentageValue == 45.5)
        #expect(slot.progress == 0.455)
        #expect(slot.megabytes == 1024)
    }

    @Test("Queue Slot Falls Back To Defaults For Missing Fields")
    func queueSlotFallsBackToDefaults() throws {
        let json = """
        { "nzo_id": "abc", "filename": "X" }
        """
        let slot = try Self.decoder.decode(SABnzbdQueueSlot.self, from: Data(json.utf8))
        #expect(slot.status == "Unknown")
        #expect(slot.priority == "Normal")
        #expect(slot.size == "0 B")
        #expect(slot.labels.isEmpty)
    }

    @Test("Unified Arr Row Prefers Live SABnzbd Progress")
    @MainActor
    func unifiedArrRowPrefersLiveSABnzbdProgress() throws {
        let arrJSON = """
        {
          "id": 42,
          "title": "Example Movie",
          "status": "downloading",
          "trackedDownloadStatus": "ok",
          "trackedDownloadState": "downloading",
          "downloadId": "SABnzbd_nzo_movie",
          "protocol": "usenet",
          "downloadClient": "SABnzbd",
          "size": 1000,
          "sizeleft": 590,
          "timeleft": "00:40:00",
          "movieId": 7
        }
        """
        let sabJSON = """
        {
          "nzo_id": "SABnzbd_nzo_movie",
          "filename": "Example.Movie.2026",
          "status": "Downloading",
          "timeleft": "0:12:34",
          "percentage": "67",
          "size": "12 GB",
          "sizeleft": "3 GB",
          "mb": "12288",
          "mbleft": "3072"
        }
        """
        let queueItem = try Self.decoder.decode(ArrQueueItem.self, from: Data(arrJSON.utf8))
        let slot = try Self.decoder.decode(SABnzbdQueueSlot.self, from: Data(sabJSON.utf8))
        let row = ArrInfoRowView(
            queueItem: queueItem,
            source: .radarr,
            linkedSABJob: SABnzbdJob(queueSlot: slot)
        )
        let chipLabels = row.chips.map { $0.label }

        #expect(queueItem.progress == 0.41)
        #expect(chipLabels.contains("67%"))
        #expect(!chipLabels.contains("41%"))
        #expect(chipLabels.contains("ETA 0:12:34"))
        #expect(chipLabels.contains("9 GB / 12 GB"))
    }

    @Test("Completed Downloads Include Successful SABnzbd History Jobs")
    @MainActor
    func completedDownloadsIncludeSuccessfulSABnzbdHistoryJobs() throws {
        let completedJSON = """
        {
          "nzo_id": "completed-job",
          "name": "Completed.Movie",
          "status": "Completed",
          "size": "4 GB",
          "completed": 1700000000
        }
        """
        let failedJSON = """
        {
          "nzo_id": "failed-job",
          "name": "Failed.Movie",
          "status": "Failed",
          "size": "4 GB",
          "completed": 1700000100
        }
        """
        let completedSlot = try Self.decoder.decode(SABnzbdHistorySlot.self, from: Data(completedJSON.utf8))
        let failedSlot = try Self.decoder.decode(SABnzbdHistorySlot.self, from: Data(failedJSON.utf8))
        let items = DownloadsViewModel().items(
            for: .completed,
            serviceManager: ArrServiceManager(),
            torrents: [:],
            sabActiveJobs: [],
            sabHistoryJobs: [SABnzbdJob(historySlot: failedSlot), SABnzbdJob(historySlot: completedSlot)],
            // The revisions form the memoisation key. A fresh view model per call
            // means any value misses the cache; they are passed explicitly rather
            // than defaulted so a caller cannot accidentally share a key across
            // different data.
            sabRevision: 1,
            torrentsRevision: 1
        )
        let sabJobs = items.compactMap { item -> SABnzbdJob? in
            guard case .sab(let job) = item else { return nil }
            return job
        }

        #expect(sabJobs.map(\.id) == ["completed-job"])
    }

    /// `DownloadsView.items` is read about twenty times per update. The sort used
    /// to run on each read, outside the cache; it now runs once per data change, so
    /// the cache has to answer for the sort order too.
    @Test("Downloads sorts inside its cache, and a new sort order is not served stale")
    @MainActor
    func downloadsSortsInsideItsCache() throws {
        func slot(_ id: String, _ name: String, size: String) throws -> SABnzbdJob {
            let json = #"{"nzo_id": "\#(id)", "name": "\#(name)", "status": "Completed", "size": "\#(size)", "completed": 1700000000}"#
            return SABnzbdJob(historySlot: try Self.decoder.decode(SABnzbdHistorySlot.self, from: Data(json.utf8)))
        }
        let jobs = [try slot("b", "Bravo", size: "1 GB"), try slot("a", "Alpha", size: "9 GB"), try slot("c", "Charlie", size: "4 GB")]
        let model = DownloadsViewModel()
        func ids(_ order: DownloadSortCriterion) -> [String] {
            model.items(
                for: .completed,
                serviceManager: ArrServiceManager(),
                torrents: [:],
                sabActiveJobs: [],
                sabHistoryJobs: jobs,
                sabRevision: 1,
                torrentsRevision: 1,
                sortedBy: order
            ).compactMap { item -> String? in
                guard case .sab(let job) = item else { return nil }
                return job.id
            }
        }
        #expect(ids(.name) == ["a", "b", "c"])
        // Same data, same revisions: only the sort order changed.
        #expect(ids(.size) == ["a", "c", "b"])
        #expect(ids(.name) == ["a", "b", "c"])
    }

    @Test("SABnzbd Completion Detection Skips Baseline And Announces Transitions")
    func sabnzbdCompletionDetectionSkipsBaselineAndAnnouncesTransitions() throws {
        let unpackingJSON = """
        {
          "nzo_id": "transitioning-job",
          "name": "Transitioning.Movie",
          "status": "Extracting",
          "size": "4 GB"
        }
        """
        let completedJSON = """
        {
          "nzo_id": "transitioning-job",
          "name": "Transitioning.Movie",
          "status": "Completed",
          "size": "4 GB",
          "completed": 1700000000
        }
        """
        let unpacking = SABnzbdJob(historySlot: try Self.decoder.decode(
            SABnzbdHistorySlot.self,
            from: Data(unpackingJSON.utf8)
        ))
        let completed = SABnzbdJob(historySlot: try Self.decoder.decode(
            SABnzbdHistorySlot.self,
            from: Data(completedJSON.utf8)
        ))

        #expect(SABnzbdServiceManager.newlyCompletedJobs(previous: nil, current: [completed]).isEmpty)
        #expect(
            SABnzbdServiceManager.newlyCompletedJobs(previous: [unpacking], current: [completed]).map(\.id)
                == ["transitioning-job"]
        )
        #expect(
            SABnzbdServiceManager.newlyCompletedJobs(previous: [completed], current: [completed]).isEmpty
        )
    }

    // MARK: - History

    @Test("History Envelope Decodes Slots")
    func historyEnvelopeDecodesSlots() throws {
        let json = """
        {
          "history": {
            "noofslots": 1,
            "ppslots": 0,
            "day_size": "1 GB",
            "week_size": "5 GB",
            "month_size": "20 GB",
            "total_size": "100 GB",
            "last_history_update": 1700000500,
            "version": "4.3.0",
            "slots": [
              {
                "nzo_id": "SABnzbd_nzo_def456",
                "name": "Completed.Release",
                "status": "Completed",
                "cat": "movies",
                "size": "2 GB",
                "bytes": "2147483648",
                "downloaded": 2147483648,
                "time_added": 1699999000,
                "completed": 1700000000,
                "download_time": 600,
                "postproc_time": 30,
                "fail_message": "",
                "storage": "/downloads/movies/Completed.Release",
                "loaded": false,
                "archive": false,
                "pp": "3",
                "stage_log": []
              }
            ]
          }
        }
        """
        let envelope = try Self.decoder.decode(SABnzbdHistoryEnvelope.self, from: Data(json.utf8))
        let history = try #require(envelope.history)

        #expect(history.lastHistoryUpdate == 1700000500)
        #expect(history.slots.count == 1)

        let slot = try #require(history.slots.first)
        #expect(slot.nzoID == "SABnzbd_nzo_def456")
        #expect(slot.bytes == 2_147_483_648)
        #expect(slot.normalizedStatus == .completed)
        #expect(slot.normalizedStatus.isTerminal)
        #expect(slot.progress == 1)
    }

    @Test("History Envelope Decodes False Shape As Nil")
    func historyEnvelopeDecodesFalseShapeAsNil() throws {
        let json = #"{ "history": false }"#
        let envelope = try Self.decoder.decode(SABnzbdHistoryEnvelope.self, from: Data(json.utf8))
        #expect(envelope.history == nil)
    }

    @Test("Post-Processing History Slot Is Active, Not Terminal")
    func postProcessingHistorySlotIsActiveNotTerminal() throws {
        let json = """
        {
          "nzo_id": "SABnzbd_nzo_ppslot",
          "name": "Unpacking.Now",
          "status": "Extracting",
          "size": "3 GB",
          "bytes": 3000000000,
          "downloaded": 3000000000,
          "completed": 0,
          "fail_message": "",
          "loaded": true,
          "archive": false,
          "stage_log": []
        }
        """
        let slot = try Self.decoder.decode(SABnzbdHistorySlot.self, from: Data(json.utf8))
        let job = SABnzbdJob(historySlot: slot)

        #expect(slot.normalizedStatus == .unpacking)
        #expect(slot.normalizedStatus.isActive)
        #expect(!slot.normalizedStatus.isTerminal)
        #expect(job.isPostProcessing)
        #expect(job.source == .history)
    }

    /// SABnzbd drops a job from its queue as soon as the transfer ends, so an
    /// unpack reads as idle to anything that only looks at the queue. That was
    /// the Active Downloads widget's bug: "No active downloads" mid-extract.
    @Test("In-Flight Jobs Include Post-Processing History, Not Finished Jobs")
    func inFlightJobsIncludePostProcessingHistory() throws {
        let queueJSON = """
        {
          "queue": {
            "status": "Downloading",
            "kbpersec": "2048",
            "slots": [
              {
                "nzo_id": "SABnzbd_nzo_dl",
                "filename": "Still.Downloading",
                "status": "Downloading",
                "percentage": "40",
                "mb": "1000",
                "mbleft": "600",
                "timeleft": "0:05:00"
              }
            ]
          }
        }
        """
        let historyJSON = """
        {
          "history": {
            "slots": [
              { "nzo_id": "SABnzbd_nzo_ex", "name": "Unpacking.Now", "status": "Extracting",
                "bytes": 3000, "downloaded": 3000, "stage_log": [] },
              { "nzo_id": "SABnzbd_nzo_ve", "name": "Verifying.Now", "status": "Verifying",
                "bytes": 3000, "downloaded": 3000, "stage_log": [] },
              { "nzo_id": "SABnzbd_nzo_ok", "name": "Already.Done", "status": "Completed",
                "bytes": 3000, "downloaded": 3000, "stage_log": [] },
              { "nzo_id": "SABnzbd_nzo_ko", "name": "Gave.Up", "status": "Failed",
                "bytes": 3000, "downloaded": 10, "fail_message": "Unpacking failed", "stage_log": [] }
            ]
          }
        }
        """
        let queue = try Self.decoder.decode(SABnzbdQueueEnvelope.self, from: Data(queueJSON.utf8)).queue
        let history = try #require(
            try Self.decoder.decode(SABnzbdHistoryEnvelope.self, from: Data(historyJSON.utf8)).history
        )

        let jobs = SABnzbdJob.inFlight(queue: queue, history: history)

        #expect(jobs.map(\.name) == ["Still.Downloading", "Unpacking.Now", "Verifying.Now"])
        #expect(jobs.map(\.isPostProcessing) == [false, true, true])
        #expect(jobs.allSatisfy { $0.normalizedStatus.isActive })
        // A failed history read still leaves the queue to report.
        #expect(SABnzbdJob.inFlight(queue: queue, history: nil).map(\.name) == ["Still.Downloading"])
        // An empty queue mid-unpack is not idle.
        #expect(SABnzbdJob.inFlight(queue: nil, history: history).map(\.name) == ["Unpacking.Now", "Verifying.Now"])
    }

    /// Queue and history are two requests; a job finishing between them is in both.
    @Test("In-Flight Jobs List A Job Caught In Both Queue And History Once")
    func inFlightJobsDeduplicateAcrossQueueAndHistory() throws {
        let queueJSON = """
        { "queue": { "slots": [
          { "nzo_id": "SABnzbd_nzo_edge", "filename": "Just.Finished", "status": "Downloading",
            "percentage": "100", "mb": "10", "mbleft": "0" }
        ] } }
        """
        let historyJSON = """
        { "history": { "slots": [
          { "nzo_id": "SABnzbd_nzo_edge", "name": "Just.Finished", "status": "Verifying",
            "bytes": 10, "downloaded": 10, "stage_log": [] }
        ] } }
        """
        let queue = try Self.decoder.decode(SABnzbdQueueEnvelope.self, from: Data(queueJSON.utf8)).queue
        let history = try Self.decoder.decode(SABnzbdHistoryEnvelope.self, from: Data(historyJSON.utf8)).history

        let jobs = SABnzbdJob.inFlight(queue: queue, history: history)

        #expect(jobs.map(\.id) == ["SABnzbd_nzo_edge"])
        #expect(jobs.first?.source == .queue)
    }

    /// The widget fetches one page of each list; SABnzbd's totals say what it left off.
    @Test("Unlisted Unpaused Count Covers Queue And Post-Processing Beyond The Page")
    func unlistedUnpausedCountCoversBothPages() throws {
        let queueJSON = """
        { "queue": { "noofslots": 3, "noofslots_total": 3, "slots": [
          { "nzo_id": "a", "filename": "A", "status": "Downloading" },
          { "nzo_id": "b", "filename": "B", "status": "Queued" }
        ] } }
        """
        let historyJSON = """
        { "history": { "ppslots": 4, "slots": [
          { "nzo_id": "c", "name": "C", "status": "Extracting", "stage_log": [] },
          { "nzo_id": "d", "name": "D", "status": "Queued", "stage_log": [] },
          { "nzo_id": "e", "name": "E", "status": "Completed", "stage_log": [] }
        ] } }
        """
        let queue = try Self.decoder.decode(SABnzbdQueueEnvelope.self, from: Data(queueJSON.utf8)).queue
        let history = try Self.decoder.decode(SABnzbdHistoryEnvelope.self, from: Data(historyJSON.utf8)).history

        // One queue job past the page, two post-processing jobs past it.
        #expect(SABnzbdJob.unlistedUnpausedCount(queue: queue, history: history) == 3)
        // A queued-for-post-processing history job ("Queued") is in flight too.
        #expect(SABnzbdJob.inFlight(queue: queue, history: history).map(\.id) == ["a", "b", "c", "d"])
        #expect(SABnzbdJob.unlistedUnpausedCount(queue: nil, history: nil) == 0)
    }

    /// A paused NZB is not active, whether it was paused on its own or sits in a
    /// paused queue (where SABnzbd still labels it "Queued"). Unpacking carries on
    /// through a download pause, so post-processing still counts.
    @Test("Unpaused Jobs Drop Paused Work But Keep Post-Processing")
    func unpausedJobsDropPausedWork() throws {
        func queue(paused: Bool) throws -> SABnzbdQueue {
            let json = """
            { "queue": { "paused": \(paused), "noofslots_total": 5, "slots": [
              { "nzo_id": "dl", "filename": "Downloading", "status": "Downloading" },
              { "nzo_id": "wait", "filename": "Waiting", "status": "Queued" },
              { "nzo_id": "held", "filename": "Held", "status": "Paused" }
            ] } }
            """
            return try Self.decoder.decode(SABnzbdQueueEnvelope.self, from: Data(json.utf8)).queue
        }
        let historyJSON = """
        { "history": { "slots": [
          { "nzo_id": "pp", "name": "Unpacking", "status": "Extracting", "stage_log": [] }
        ] } }
        """
        let history = try Self.decoder.decode(SABnzbdHistoryEnvelope.self, from: Data(historyJSON.utf8)).history

        let running = try queue(paused: false)
        #expect(SABnzbdJob.inFlight(queue: running, history: history).map(\.id) == ["dl", "wait", "held", "pp"])
        #expect(SABnzbdJob.unpaused(queue: running, history: history).map(\.id) == ["dl", "wait", "pp"])
        #expect(SABnzbdJob.unlistedUnpausedCount(queue: running, history: history) == 2)

        let paused = try queue(paused: true)
        #expect(SABnzbdJob.unpaused(queue: paused, history: history).map(\.id) == ["pp"])
        #expect(SABnzbdJob.unlistedUnpausedCount(queue: paused, history: history) == 0)
    }

    @Test("Failed History Slot Surfaces Fail Message")
    func failedHistorySlotSurfacesFailMessage() throws {
        let json = """
        {
          "nzo_id": "SABnzbd_nzo_failed",
          "name": "Broken.Release",
          "status": "Failed",
          "size": "0 B",
          "bytes": 0,
          "downloaded": 0,
          "completed": 1700000900,
          "fail_message": "Unpacking failed, archive files missing",
          "loaded": false,
          "archive": true,
          "stage_log": []
        }
        """
        let slot = try Self.decoder.decode(SABnzbdHistorySlot.self, from: Data(json.utf8))
        let job = SABnzbdJob(historySlot: slot)

        #expect(slot.normalizedStatus == .failed)
        #expect(slot.normalizedStatus.isTerminal)
        #expect(!job.isPostProcessing)
        #expect(job.failureMessage == "Unpacking failed, archive files missing")
    }

    // MARK: - Status normalization

    @Test("Normalized Status Maps Raw SABnzbd Values", arguments: [
        ("queued", SABnzbdNormalizedStatus.waiting),
        ("Grabbing", .waiting),
        ("Downloading", .downloading),
        ("Paused", .paused),
        ("Verifying", .repairing),
        ("Repairing", .repairing),
        ("Extracting", .unpacking),
        ("Unpacking", .unpacking),
        ("Moving", .processing),
        ("Running", .processing),
        ("Completed", .completed),
        ("Failed", .failed)
    ])
    func normalizedStatusMapsRawValues(raw: String, expected: SABnzbdNormalizedStatus) {
        #expect(SABnzbdNormalizedStatus(rawValue: raw) == expected)
    }

    @Test("Normalized Status Falls Back To Unknown")
    func normalizedStatusFallsBackToUnknown() {
        let status = SABnzbdNormalizedStatus(rawValue: "SomeNewSABStatus")
        guard case .unknown(let raw) = status else {
            Issue.record("Expected .unknown case")
            return
        }
        #expect(raw == "SomeNewSABStatus")
        #expect(!status.isActive)
        #expect(!status.isTerminal)
    }

    // MARK: - Authentication and command envelopes

    @Test("Authentication Envelope Decodes Auth Kind", arguments: [
        ("apikey", SABnzbdAuthentication.apiKey),
        ("nzbkey", .nzbKey),
        ("badkey", .badKey)
    ])
    func authenticationEnvelopeDecodesAuthKind(raw: String, expected: SABnzbdAuthentication) throws {
        let json = #"{ "auth": "\#(raw)" }"#
        let envelope = try Self.decoder.decode(SABnzbdAuthenticationEnvelope.self, from: Data(json.utf8))
        #expect(envelope.authentication == expected)
    }

    @Test("Command Response Decodes Error Shape")
    func commandResponseDecodesErrorShape() throws {
        let json = """
        { "status": false, "error": "NZB not found" }
        """
        let response = try Self.decoder.decode(SABnzbdCommandResponse.self, from: Data(json.utf8))
        #expect(response.status == false)
        #expect(response.error == "NZB not found")
        #expect(response.nzoIDs.isEmpty)
    }

    @Test("Command Response Decodes Success Shape With Nzo IDs")
    func commandResponseDecodesSuccessShapeWithNzoIDs() throws {
        let json = """
        { "status": true, "nzo_ids": ["SABnzbd_nzo_1", "SABnzbd_nzo_2"] }
        """
        let response = try Self.decoder.decode(SABnzbdCommandResponse.self, from: Data(json.utf8))
        #expect(response.status == true)
        #expect(response.nzoIDs == ["SABnzbd_nzo_1", "SABnzbd_nzo_2"])
    }

    // MARK: - API error descriptions

    @Test("API Error Extracts Message From JSON Body")
    func apiErrorExtractsMessageFromJSONBody() throws {
        let body = #"{ "status": false, "error": "API Key Incorrect" }"#
        let error = SABnzbdAPIError.http(status: 200, body: body)
        let description = try #require(error.errorDescription)
        #expect(description.contains("API Key Incorrect"))
    }

    @Test("API Error Falls Back To Raw Body When Not JSON")
    func apiErrorFallsBackToRawBodyWhenNotJSON() throws {
        let error = SABnzbdAPIError.http(status: 500, body: "Internal Server Error")
        let description = try #require(error.errorDescription)
        #expect(description.contains("Internal Server Error"))
    }

    @Test("Insufficient API Key Error Has Descriptive Message")
    func insufficientAPIKeyErrorHasDescriptiveMessage() throws {
        let description = try #require(SABnzbdAPIError.insufficientAPIKey.errorDescription)
        #expect(description.contains("full SABnzbd API key"))
    }
}
