import Foundation
import Testing
@testable import TrackexDiagnostics

@Suite("Diagnostics export flow (#312)")
struct DiagnosticsExportFlowTests {
    private let urls = [URL(fileURLWithPath: "/tmp/synthetic-log.txt")]

    @Test func completeResultOpensTheSheetWithNoWarning() throws {
        var flow = DiagnosticsExportFlow()
        let ticketopt = flow.begin(.logs)
        let ticket = try #require(ticketopt)
        flow.finish(ticket, urls: urls, warning: nil)
        #expect(flow.shareURLs == urls)
        #expect(flow.reviewWarning == nil)
        flow.sharingEnded()
        #expect(flow.canStart)
        #expect(flow.reviewWarning == nil)
    }

    @Test func partialResultIsExplainedBeforeTheSheetAndCanBeCancelled() throws {
        var flow = DiagnosticsExportFlow()
        let ticketopt = flow.begin(.logs)
        let ticket = try #require(ticketopt)
        flow.finish(ticket, urls: urls, warning: "Watch logs are missing or partial.")
        #expect(flow.shareURLs == nil)
        #expect(flow.reviewWarning == "Watch logs are missing or partial.")
        #expect(!flow.canStart)
        flow.cancelReview()
        #expect(flow.shareURLs == nil)
        #expect(flow.canStart)
        #expect(flow.reviewWarning == nil)
    }

    @Test func continuingOpensTheSheetOnce() throws {
        var flow = DiagnosticsExportFlow()
        let ticketopt = flow.begin(.logs)
        let ticket = try #require(ticketopt)
        flow.finish(ticket, urls: urls, warning: "Partial.")
        flow.continueSharing()
        #expect(flow.shareURLs == urls)
        #expect(flow.reviewWarning == nil)
    }

    @Test func retryStartsTheSameOutputAgainAndDropsTheOldWarning() throws {
        var flow = DiagnosticsExportFlow()
        let firstopt = flow.begin(.logs)
        let first = try #require(firstopt)
        flow.finish(first, urls: urls, warning: "Partial.")
        let againopt = flow.retry()
        let again = try #require(againopt)
        #expect(again.kind == .logs)
        #expect(flow.preparing == .logs)
        #expect(flow.reviewWarning == nil)
        flow.finish(first, urls: urls, warning: "Old.")   // a late completion of the first is ignored
        #expect(flow.preparing == .logs)
        flow.finish(again.ticket, urls: urls, warning: nil)
        #expect(flow.shareURLs == urls)
    }

    @Test func secondTapOrOtherOutputCannotReplaceAPendingExport() throws {
        var flow = DiagnosticsExportFlow()
        let ticketopt = flow.begin(.logs)
        let ticket = try #require(ticketopt)
        let twice = flow.begin(.logs)
        let other = flow.begin(.zones)
        #expect(twice == nil)
        #expect(other == nil)
        flow.finish(ticket, urls: urls, warning: "Partial.")
        let whileReviewing = flow.begin(.zones)
        #expect(whileReviewing == nil)
        flow.continueSharing()
        let whileSharing = flow.begin(.zones)
        #expect(whileSharing == nil)
        #expect(flow.shareURLs == urls)
    }

    @Test func failureIsScopedToItsOutputAndRestoresTheActions() throws {
        var flow = DiagnosticsExportFlow()
        let ticketopt = flow.begin(.zones)
        let ticket = try #require(ticketopt)
        flow.fail(ticket, message: "Zones could not be read.")
        #expect(flow.canStart)
        #expect(flow.failure(for: .zones) == "Zones could not be read.")
        #expect(flow.failure(for: .logs) == nil)
        _ = flow.begin(.logs)
        #expect(flow.failure(for: .zones) == nil)   // starting anything clears it
    }

    @Test func warningNeverCarriesOverToAnotherExport() throws {
        var flow = DiagnosticsExportFlow()
        let firstopt = flow.begin(.logs)
        let first = try #require(firstopt)
        flow.finish(first, urls: urls, warning: "Partial.")
        flow.cancelReview()
        let secondopt = flow.begin(.zones)
        let second = try #require(secondopt)
        flow.finish(second, urls: urls, warning: nil)
        #expect(flow.reviewWarning == nil)
        #expect(flow.shareURLs == urls)
    }
}
