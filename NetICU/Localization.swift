import SwiftUI
import Combine

/// UI string management — the app is English-only.
@MainActor
final class Localizer: ObservableObject {

    /// Always left-to-right (English).
    var isRTL: Bool { false }

    /// String for a key; returns the key itself if missing.
    func t(_ key: String) -> String {
        Localizer.table[key] ?? key
    }

    // MARK: - Number formatting

    /// Whole number (milliseconds).
    func n0(_ v: Double?) -> String { v == nil ? "—" : String(Int(v!.rounded())) }
    /// Number with one decimal place.
    func n1(_ v: Double?) -> String { v == nil ? "—" : String(format: "%.1f", v!) }
    /// Plain integer.
    func int(_ v: Int) -> String { String(v) }
    /// Percentage.
    func pct(_ v: Double) -> String { String(Int(v.rounded())) + "%" }

    /// Quality label for a score.
    func quality(_ score: Int) -> String {
        switch score {
        case 85...100: return t("excellent")
        case 70..<85:  return t("good")
        case 50..<70:  return t("medium")
        case 30..<50:  return t("poor")
        default:       return t("critical")
        }
    }

    // MARK: - String table

    private static let table: [String: String] = [
        "dashboard":      "Dashboard",
        "monitors":       "Monitors",
        "add_monitor":    "Add monitor",
        "edit_monitor":   "Edit monitor",
        "edit":           "Edit",
        "delete":         "Delete",
        "start":          "Start",
        "stop":           "Stop",
        "monitoring":     "Monitoring",
        "stopped":        "Stopped",
        "ping":           "Ping",
        "average":        "Average",
        "jitter":         "Jitter",
        "loss":           "Packet loss",
        "min":            "Min",
        "max":            "Max",
        "samples":        "Samples",
        "ping_trend":     "Ping trend",
        "jitter_trend":   "Jitter trend",
        "collecting":     "Collecting data…",
        "public_ip":      "Public IP",
        "local_ip":       "Local IP",
        "name":           "Display name",
        "host":           "Domain, IP or URL",
        "port":           "Port",
        "enabled":        "Enabled",
        "disabled":       "Disabled",
        "save":           "Save",
        "cancel":         "Cancel",
        "open_window":    "Open window",
        "quit":           "Quit",
        "interval":       "Measurement interval",
        "active":         "Active",
        "worst":          "Worst quality",
        "avg_score":      "Average score",
        "excellent":      "Excellent",
        "good":           "Good",
        "medium":         "Fair",
        "poor":           "Poor",
        "critical":       "Critical",
        "no_monitors":    "No monitors yet",
        "seconds":        "s",
        "ms":             "ms",
        "your_connection": "Your connection",
        "tagline":        "Internet, in intensive care",
        "refresh_ip":     "Refresh IP",
        "auto_refresh_ip": "Refresh public IP automatically (every 5 min)",
        "ip_privacy_help": "Your public IP is looked up via third-party services (api.ipify.org, ifconfig.me, icanhazip.com). When this is off, NetICU only contacts them when you press the refresh button on the dashboard.",
        "name_ph":        "e.g. Game server",
        "host_ph":        "google.com or 1.1.1.1",
        "sort":           "Sort",
        "sort_manual":    "Manual (drag)",
        "sort_name":      "Name",
        "sort_ping":      "Ping (low→high)",
        "sort_quality":   "Quality (best first)",
        "p95":            "p95",
        "timing_breakdown": "Timing breakdown",
        "dns":            "DNS",
        "ttfb":           "TTFB",
        "breakdown_note": "DNS/TCP/TLS are measured on a new connection; TTFB updates each request.",
        "breakdown_help": "This splits a request into its parts. A high number doesn't always mean a slow network: high TTFB while TCP is low means the SERVER is slow to respond (its software/load/config), not your connection. High TCP means network distance; high DNS means a resolver issue. Tip: compare several targets — if only one is slow, it's that server, not you.",
        "diag_server":    "Likely the server (slow to respond)",
        "diag_network":   "Likely the network / distance",
        "diag_dns":       "Likely DNS resolution",
        "server_vs_net":  "Server vs. your network",
        "proxy":          "Proxy",
        "use_proxy":      "Use a proxy for this monitor",
        "proxy_type":     "Type",
        "proxy_host":     "Proxy host",
        "proxy_port":     "Proxy port",
        "proxy_help":     "Requests for this monitor go through this proxy (e.g. a local SOCKS/HTTP proxy at 127.0.0.1).",
        "via_proxy":      "via proxy",
        "alerts":         "Alert",
        "enable_alert":   "Notify me when ping stays high",
        "alert_threshold": "Ping threshold (ms)",
        "alert_duration": "For at least (seconds)",
        "alert_help":     "You'll get a notification if ping stays above the threshold for this long (a timeout counts too), or if at least 30% of pings get no reply within a minute. You'll get another one when it is back to normal. macOS will ask for notification permission once.",
        "alert_on":       "alert on",
        "recent_logs":    "Recent logs",
        "logs_timeout":   "timeout",
        "clear_history":  "Clear history",
        "clear_history_confirm": "Clear this monitor's history? This can't be undone.",
        "clear":          "Clear",
        "calibration":    "Quality calibration",
        "calib_excellent": "Excellent ping at or below",
        "calib_bad":      "Bad ping at or above",
        "calib_loss":     "Bad packet loss at",
        "calib_reset":    "Reset to defaults",
        "calib_help":     "Tune these to your network. On slower networks raise the thresholds so the score and the menu-bar circle aren't always red. Affects the quality score everywhere.",
        "score_formula":  "Score formula (weights)",
        "menubar_section": "Menu bar",
        "menubar_top":    "Top number (ping of)",
        "menubar_bottom": "Bottom number (ping of)",
        "menubar_auto":   "Auto (worst monitor)",
        "menubar_help":   "Each line shows the ping of the chosen monitor, colored by its status. Pick a different monitor for top and bottom.",
        "weights_help":   "How much each factor counts toward the percentage. Weights are normalized automatically.",

        // Zones and verdict
        "zone":           "Location",
        "zone_auto":      "Automatic",
        "zone_domestic":  "Domestic",
        "zone_international": "International",
        "zone_help":      "NetICU compares domestic and international monitors to find where a problem is. Automatic treats .ir addresses as domestic, so choose Domestic yourself for sites such as digikala.com. Two monitors in each location give the clearest answer.",
        "proxy_system_help": "Requests follow the proxy set in macOS network settings, as Safari does. Without a proxy, monitors now ignore that setting and connect directly.",

        // Outage history
        "outage_history": "Outage history",
        "daily_report":   "Daily report",
        "outages":        "Outages",
        "period":         "Period",
        "today":          "Today",
        "days_7":         "7 days",
        "days_30":        "30 days",
        "days_90":        "90 days",
        "day":            "Day",
        "monitor":        "Monitor",
        "availability":   "Answered",
        "downtime":       "Total outage",
        "longest":        "Longest",
        "ongoing":        "Ongoing",
        "now":            "now",
        "no_history":     "No measurements in this period yet",
        "no_outages":     "No outages in this period",
        "more_in_csv":    "Only the newest 300 are listed. The CSV file has all of them.",
        "history_note":   "An outage is two or more pings in a row without a reply. Time when your Mac was asleep, or NetICU was closed or stopped, is not counted. Records are kept on this Mac for 90 days.",
        "export_csv":     "Export CSV",
        "export_outages": "Outages",
        "export_daily":   "Daily report",
        "export_failed":  "The file could not be saved",
        "clear_outages_confirm": "Clear the outage history and daily reports of all monitors? This can't be undone.",

        // About
        "about":          "About",
        "about_desc":     "NetICU monitors the quality of your internet AND the performance of specific servers in real time — ping, jitter, packet loss and a DNS/TCP/TLS/TTFB breakdown — so you can tell whether a slowdown is your network or the server itself.",
        "developer":      "Developer",
        "developer_name": "Aliasghar Honarmand with the Help of Claude",
        "version":        "Version",
        "glossary":       "What the metrics mean",
        "close":          "Close",
        "score":          "Quality score",

        // Metric help (used for both tooltips and the glossary)
        "current_help":   "The most recent ping measurement.",
        "ping_help":      "Round-trip time of a request to the target. Lower is better.",
        "average_help":   "Average ping over the recent window.",
        "jitter_help":    "How much ping varies between consecutive measurements. Low = stable.",
        "p95_help":       "95% of measurements were better (lower) than this — your typical worst case. Averages hide the occasional bad spikes that ruin calls and gaming.",
        "loss_help":      "Percent of measurement rounds that got no reply. Even 1–2% hurts video calls.",
        "min_help":       "Lowest ping observed.",
        "max_help":       "Highest ping observed.",
        "samples_help":   "Number of measurements kept.",
        "score_help":     "Combines ping, jitter and loss into one 0–100 score with an A–F grade. Loss also limits the highest possible score, so fast replies can't hide an outage.",
        "dns_help":       "Time to resolve the domain name to an IP address.",
        "tcp_help":       "Time for the TCP connection handshake.",
        "tls_help":       "Time for the secure HTTPS handshake.",
        "ttfb_help":      "Time until the server's first response byte (server responsiveness).",
    ]
}
