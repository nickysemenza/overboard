import Foundation
import OverboardCore

nonisolated struct FileIndexScanRequest: Sendable {
    var root: URL
    var exclusions: [String]
    var generation: String
    var index: FileNameIndex
    var roots: [URL]
}

nonisolated struct FileIndexBatchRefreshRequest: Sendable {
    var changes: [FileIndexChange]
    var roots: [URL]
    var exclusions: [String]
    var index: FileNameIndex
}

nonisolated struct FileIndexOperations: Sendable {
    var search: @Sendable (FileNameIndex, String, LauncherSearchContext) async throws -> [LauncherResult] = {
        try await $0.search($1, context: $2)
    }

    var scan: @Sendable (FileIndexScanRequest) async throws -> [String] = { request in
        try await FileMetadataScanner.scan(
            root: request.root,
            exclusions: request.exclusions,
            generation: request.generation,
            index: request.index,
            roots: request.roots
        )
    }

    var refresh: (@Sendable (FileIndexRefreshRequest) async throws -> [String])?

    var refreshBatch: @Sendable (FileIndexBatchRefreshRequest) async throws -> [String] = { request in
        try await FileMetadataScanner.refreshBatch(
            request.changes,
            roots: request.roots,
            exclusions: request.exclusions,
            index: request.index
        )
    }

    init(
        search: (@Sendable (FileNameIndex, String, LauncherSearchContext) async throws -> [LauncherResult])? = nil,
        scan: (@Sendable (FileIndexScanRequest) async throws -> [String])? = nil,
        refresh: (@Sendable (FileIndexRefreshRequest) async throws -> [String])? = nil
    ) {
        if let search {
            self.search = search
        }
        if let scan {
            self.scan = scan
        }
        self.refresh = refresh
        if let refresh {
            self.refreshBatch = { request in
                var failures: [String] = []
                for change in request.changes {
                    try Task.checkCancellation()
                    let issues = try await refresh(FileIndexRefreshRequest(
                        path: change.path,
                        roots: request.roots,
                        exclusions: request.exclusions,
                        index: request.index,
                        scope: change.scope
                    ))
                    failures += issues
                }
                return failures
            }
        }
    }
}

nonisolated struct FileIndexRefreshRequest: Sendable {
    var path: URL
    var roots: [URL]
    var exclusions: [String]
    var index: FileNameIndex
    var scope: FileIndexRefreshScope = .entry
}
