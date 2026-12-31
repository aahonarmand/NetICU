import SwiftUI
import UniformTypeIdentifiers

/// Outage history: a daily report, the list of outages, and CSV export.
struct OutageHistoryView: View {
    @EnvironmentObject var loc: Localizer
    @ObservedObject var store: OutageStore

    @State private var periodDays = 7
    @State private var exportDocument = CSVDocument(text: "")
    @State private var exportName = ""
    @State private var showExporter = false
    @State private var exportError: String?
    @State private var showClearConfirm = false

    private static let maximumListed = 300

    var body: some View {
        let start = store.periodStart(days: periodDays)
        let outages = store.recentOutages(since: start)
        let report = store.dailyReport(since: start)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                controls(outages: outages, report: report)
                reportCard(report)
                outagesCard(outages)
                Text(loc.t("history_note")).font(.caption2).foregroundStyle(Theme.textSecondary)
            }
            .padding(20)
        }
        .background(Theme.bg)
        .navigationTitle(loc.t("outage_history"))
        .fileExporter(isPresented: $showExporter, document: exportDocument,
                      contentType: .commaSeparatedText, defaultFilename: exportName) { result in
            if case .failure(let error) = result { exportError = error.localizedDescription }
        }
        .alert(loc.t("export_failed"), isPresented: exportFailed) {
            Button(loc.t("close")) { exportError = nil }
        } message: {
            Text(exportError ?? "")
        }
    }

    private var exportFailed: Binding<Bool> {
        Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })
    }

    private func controls(outages: [Outage], report: [DailyReportRow]) -> some View {
        HStack(spacing: 10) {
            Picker(loc.t("period"), selection: $periodDays) {
                Text(loc.t("today")).tag(1)
                Text(loc.t("days_7")).tag(7)
                Text(loc.t("days_30")).tag(30)
                Text(loc.t("days_90")).tag(90)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 340)
            Spacer()
            Menu(loc.t("export_csv")) {
                Button(loc.t("export_outages")) { export(OutageCSV.outages(outages), "NetICU-outages") }
                    .disabled(outages.isEmpty)
                Button(loc.t("export_daily")) { export(OutageCSV.daily(report), "NetICU-daily-report") }
                    .disabled(report.isEmpty)
            }
            .fixedSize()
            Button(loc.t("clear"), role: .destructive) { showClearConfirm = true }
                .disabled(store.outages.isEmpty && store.days.isEmpty)
                .confirmationDialog(loc.t("clear_outages_confirm"), isPresented: $showClearConfirm,
                                    titleVisibility: .visible) {
                    Button(loc.t("clear"), role: .destructive) { store.clearAll() }
                    Button(loc.t("cancel"), role: .cancel) {}
                }
        }
    }

    private func export(_ text: String, _ name: String) {
        exportDocument = CSVDocument(text: text)
        exportName = name
        showExporter = true
    }

    // MARK: Daily report

    private func reportCard(_ report: [DailyReportRow]) -> some View {
        card(loc.t("daily_report")) {
            if report.isEmpty {
                empty(loc.t("no_history"))
            } else {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                    GridRow {
                        ForEach(["day", "monitor", "availability", "average", "outages", "downtime", "longest"], id: \.self) {
                            Text(loc.t($0)).font(.caption).foregroundStyle(Theme.textSecondary)
                        }
                    }
                    ForEach(report) { row in
                        GridRow {
                            Text(row.day.formatted(date: .abbreviated, time: .omitted))
                            Text(row.name).lineLimit(1)
                            Text(String(format: "%.1f%%", row.availability))
                                .foregroundStyle(row.availability >= 99 ? Theme.qGreen
                                                 : row.availability >= 95 ? Theme.qYellow : Theme.qRed)
                            Text(row.averageMs == nil ? "—" : "\(loc.n0(row.averageMs)) \(loc.t("ms"))")
                            Text(loc.int(row.outages))
                            Text(row.outages > 0 ? Self.length(row.downtime) : "—")
                            Text(row.outages > 0 ? Self.length(row.longest) : "—")
                        }
                        .font(.callout)
                    }
                }
            }
        }
    }

    // MARK: Outages

    private func outagesCard(_ outages: [Outage]) -> some View {
        card("\(loc.t("outages")) (\(outages.count))") {
            if outages.isEmpty {
                empty(loc.t("no_outages"))
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(outages.prefix(Self.maximumListed)) { outage in
                        outageRow(outage)
                        Divider().opacity(0.25)
                    }
                }
                if outages.count > Self.maximumListed {
                    Text(loc.t("more_in_csv")).font(.caption2).foregroundStyle(Theme.textSecondary)
                }
            }
        }
    }

    private func outageRow(_ outage: Outage) -> some View {
        HStack(spacing: 10) {
            Image(systemName: outage.isConnection ? "wifi.exclamationmark" : "server.rack")
                .foregroundStyle(outage.isConnection ? Theme.qRed : Theme.qOrange)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(outage.name).font(.callout)
                Text("\(outage.start.formatted(date: .abbreviated, time: .standard)) – \(outage.isOngoing ? loc.t("now") : outage.end.formatted(date: .omitted, time: .standard))")
                    .font(.caption2).foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            if outage.isOngoing {
                Text(loc.t("ongoing")).font(.caption2.weight(.semibold)).foregroundStyle(Theme.qRed)
            }
            Text(Self.length(outage.duration)).font(.callout.monospacedDigit())
        }
        .padding(.vertical, 6)
    }

    // MARK: Pieces

    private func empty(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(Theme.textSecondary)
            .frame(maxWidth: .infinity).padding(.vertical, 12)
    }

    private func card<C: View>(_ title: String, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.stroke.opacity(0.6), lineWidth: 1))
    }

    /// Short duration such as "45s", "3m 5s" or "2h 10m".
    static func length(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded())
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \(s % 3600 / 60)m"
    }
}

/// CSV text for the save panel.
nonisolated struct CSVDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.commaSeparatedText] }
    var text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        text = String(decoding: configuration.file.regularFileContents ?? Data(), as: UTF8.self)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

/// One-sentence answer to "where is the problem?".
struct VerdictCard: View {
    let verdict: NetworkVerdict
    var compact = false

    private var color: Color {
        switch verdict.severity {
        case .neutral: return Theme.qGray
        case .good:    return Theme.qGreen
        case .warning: return Theme.qYellow
        case .bad:     return Theme.qRed
        }
    }
    private var icon: String {
        switch verdict.severity {
        case .neutral: return "hourglass"
        case .good:    return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .bad:     return "xmark.octagon.fill"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(color).font(compact ? .callout : .title3)
            VStack(alignment: .leading, spacing: 3) {
                Text(verdict.title).font(compact ? .callout.weight(.semibold) : .headline)
                if !verdict.detail.isEmpty {
                    Text(verdict.detail).font(compact ? .caption2 : .callout).foregroundStyle(Theme.textSecondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(compact ? 12 : 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: compact ? 0 : 14))
    }
}
