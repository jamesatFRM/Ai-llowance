import Foundation

/// Shared by the actual status item and its Settings preview.
public enum MenuEntryPresentation {
    public static func value(_ entry: MenuEntry, preferences: MenuPreferences) -> String {
        (entry.isLastKnown ? "~" : "") + currentValue(entry, preferences: preferences)
    }
    private static func currentValue(_ entry: MenuEntry, preferences: MenuPreferences) -> String {
        if entry.isBalance { return entry.balanceUSD?.formatted(.currency(code: "USD").precision(.fractionLength(0...2))) ?? "—" }
        if !entry.isUnlimited && entry.remainingPercent == nil { return "—" }
        var value = entry.isUnlimited ? "∞" : entry.remainingPercent.map { "\(Int($0))%" } ?? "—"
        if !entry.isUnlimited, let period = entry.primaryPeriod {
            if period == "Week" {
                if preferences.showSessionInMenuBar, preferences.weeklyMenuLabel != .none { value = preferences.weeklyMenuLabel.title + " " + value }
            } else if period == "5h" {
                if preferences.sessionMenuLabel != .none { value = preferences.sessionMenuLabel.title + " " + value }
            } else { value = period + " " + value }
        }
        if preferences.showSessionInMenuBar, entry.showsSession, !entry.isUnlimited {
            value += " · " + (preferences.sessionMenuLabel == .none ? "" : preferences.sessionMenuLabel.title + " ") + (entry.sessionRemainingPercent.map { "\(Int($0))%" } ?? "—")
        }
        guard entry.accountCount > 1, preferences.display != .byAccount else { return value }
        return value + (preferences.aggregation == .average ? " avg" : " lowest")
    }
    public static func title(_ entry: MenuEntry, preferences: MenuPreferences) -> String {
        if preferences.compactMenuBar {
            var compact = preferences
            compact.weeklyMenuLabel = .none
            compact.sessionMenuLabel = entry.showsSession ? .none : .short
            return value(entry, preferences: compact).replacingOccurrences(of: " · ", with: "/")
        }
        let name = preferences.showAccountNames && (preferences.display == .byAccount || entry.isBalance) ? "\(String(entry.label.prefix(12))) " : ""
        return name + value(entry, preferences: preferences)
    }
}
