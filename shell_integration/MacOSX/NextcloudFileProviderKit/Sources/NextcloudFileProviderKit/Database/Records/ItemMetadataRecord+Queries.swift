//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
import GRDB

///
/// Query expressions for the `itemMetadata` table.
///
/// Locations are compared on the normalized key columns, so callers pass stored locations and normalization happens here. Dates are bound as the stored number, never as a `Date`, because a `Date` would be bound as text and never compare equal to a `REAL` column.
///
extension ItemMetadataRecord {
    typealias Columns = CodingKeys

    /// A root row shares the same parent URL as top-level items.
    static var isFilesRoot: SQLExpression {
        Columns.ocId == NSFileProviderItemIdentifier.rootContainer.rawValue
            || (Columns.directory == true && Columns.fileName == SendableItemMetadata.filesRootPlaceholderName)
    }

    /// Match the root, normalized parent path, and normalized filename together.
    static func matchesStoredParentLocationAndFileName(
        parent: DAVPath,
        fileName: String
    ) -> SQLExpression {
        matchesStoredParentLocation(parent, includingDescendants: false)
            && Columns.normalizedFileName == fileName.precomposedStringWithCanonicalMapping
    }

    /// Rows in a directory, optionally including everything beneath it.
    ///
    /// Descendants are matched with a half-open range over the indexed key: every key starting with `<directory>/` sorts between `<directory>/` and `<directory>0`, as `0` is the code point after `/`. The comparison is byte-wise, so it is case-sensitive and needs no pattern escaping.
    ///
    static func matchesStoredParentLocation(_ parent: DAVPath, includingDescendants: Bool) -> SQLExpression {
        let normalizedParentPath = parent.path.precomposedStringWithCanonicalMapping
        let matchesRoot = Columns.davRoot == parent.root.rawValue
        let matchesExactParent = Columns.normalizedParentPath == normalizedParentPath

        guard includingDescendants else {
            return matchesRoot && matchesExactParent
        }

        // Bound the combined lookup so SQLite can search both the DAV root and path in the index.
        let isInSubtreeScanRange = Columns.normalizedParentPath >= normalizedParentPath
            && Columns.normalizedParentPath < normalizedParentPath + "0"
        let isExactParentOrDescendant = matchesExactParent
            || Columns.normalizedParentPath >= normalizedParentPath + "/"

        return matchesRoot && isInSubtreeScanRange && isExactParentOrDescendant
    }

    /// Rows synchronized after the given moment.
    static func syncedAfter(_ date: Date) -> SQLExpression {
        Columns.syncTime > date.timeIntervalSinceReferenceDate
    }

    static func syncedBefore(_ date: Date) -> SQLExpression {
        Columns.syncTime < date.timeIntervalSinceReferenceDate
    }

    /// The revision of the row's current state, raised by a trigger on every write of a record column. Not part of the record.
    static let revisionColumn = Column("revision")

    /// The revision of the row state last handed to the system. Not part of the record, see `FilesDatabaseManager.markReported(_:unless:)`.
    static let reportedRevisionColumn = Column("reportedRevision")

    /// The mark of a row the system holds other state of than the database. Below every revision, as revisions start at 1.
    static let otherStateReportedRevision: Int64 = 0

    /// The remote state at which the working-set scan last reconciled a directory's materialized subtree. Not part of the record, see `FilesDatabaseManager.recordScannedRemoteStates(_:forgetting:)`.
    static let scannedRemoteStateColumn = Column("scannedRemoteState")

    /// Rows whose current state the system has not received yet.
    static var hasUnreportedState: SQLExpression {
        reportedRevisionColumn == nil || revisionColumn > reportedRevisionColumn
    }

    /// Rows the system holds some state of, but not the current one.
    static var hasOutdatedReportedState: SQLExpression {
        reportedRevisionColumn != nil && revisionColumn > reportedRevisionColumn
    }

    static let uploadErrorStatuses = [
        Status.uploadError.rawValue,
        Status.uploadAwaitingReconciliation.rawValue,
        Status.uploadConflictCopy.rawValue
    ]

    static var hasPendingUpload: SQLExpression {
        Columns.deleted == false
            && (Columns.status == Status.inUpload.rawValue
                || isUploading
                || isUploadingConflictCopy
                || (uploadErrorStatuses.contains(Columns.status) && Columns.uploaded == false))
    }

    /// Rows which the file provider has materialized: visited directories and downloaded files.
    static var isMaterialised: SQLExpression {
        (Columns.directory == true && Columns.visitedDirectory == true)
            || (Columns.directory == false && Columns.downloaded == true)
    }

    /// The transfers whose status must be reset before synchronization resumes.
    static var hasActiveTransfer: SQLExpression {
        isDownloading || isUploading
    }

    /// Allow listings to refresh interrupted downloads and keep interrupted uploads pending.
    /// Clear ordinary upload attempt IDs. Conflict copies keep their session so they can verify an earlier write.
    static var interruptedTransferAssignments: [ColumnAssignment] {
        let status = SQL("""
        CASE
            WHEN \(isDownloading) THEN \(Status.normal.rawValue)
            WHEN \(isUploading) THEN \(Status.uploadError.rawValue)
            ELSE \(Columns.status)
        END
        """).sqlExpression
        let session = SQL("CASE WHEN \(isUploading) THEN '' ELSE \(Columns.session) END").sqlExpression
        return [
            Columns.status.set(to: status),
            Columns.session.set(to: session)
        ]
    }

    private static var isDownloading: SQLExpression {
        [Status.inDownload.rawValue, Status.downloading.rawValue].contains(Columns.status)
    }

    private static var isUploading: SQLExpression {
        Columns.status == Status.uploading.rawValue
    }

    private static var isUploadingConflictCopy: SQLExpression {
        Columns.status == Status.uploadConflictCopy.rawValue && Columns.session != ""
    }

    /// Downloaded, live files that are neither pinned nor local conflict copies.
    static var isEvictableFile: SQLExpression {
        Columns.directory == false
            && Columns.downloaded == true
            && Columns.deleted == false
            && Columns.keepDownloaded == false
            && Columns.status != Status.uploadConflictCopy.rawValue
    }

    /// Rows whose raw file name ends with the suffix, compared byte-wise.
    static func fileNameEnds(with suffix: String) -> SQL {
        "substr(\(Columns.fileName), -length(\(suffix))) = \(suffix)"
    }
}
