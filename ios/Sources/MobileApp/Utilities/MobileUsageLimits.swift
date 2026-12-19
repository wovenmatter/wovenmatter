import SwiftUI

/// Live allowances for the accounts on this device's Macs and Linux machines.
struct MobileUsageLimits: View {
    let model: MobileModel

    var body: some View {
        let machines = model.app.machines.connectedMachines
        let offline = machines.filter { !$0.isOnline }.map(\.name)
        if machines.isEmpty {
            VStack(spacing: 16) {
                notice("See your usage limits", detail: "Connect a Mac or Linux machine to see the limits for its signed-in accounts.")
                Button("Connect a device") { model.openConnect() }
                    .buttonStyle(WovenPrimaryButtonStyle())
                    .accessibilityIdentifier("usage-limits-connect")
            }
            .padding(.top, 48)
        } else if offline.count == machines.count {
            notice("Your machines are offline", detail: "Limits will appear when a Mac or Linux machine comes online.")
                .padding(.top, 48)
        } else if let limits = model.app.usage.limits {
            if !limits.accounts.isEmpty {
                // Keep reset times and pace marks in step with the clock.
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    VStack(alignment: .leading, spacing: 28) {
                        ForEach(limits.accounts) { account in
                            MobileUsageAccount(account: account, now: context.date)
                        }
                    }
                }
            } else if limits.unreached.count < machines.count - offline.count {
                notice("No limits reported", detail: "Check the accounts signed in on your online machines.")
                    .padding(.top, 48)
            }
            if !limits.unreached.isEmpty {
                UsageErrorNotice(text: "Couldn’t read limits from \(limits.unreached.joined(separator: ", ")).")
            }
            if !offline.isEmpty {
                Text("\(offline.joined(separator: ", ")) \(offline.count == 1 ? "is" : "are") offline.")
                    .font(.footnote)
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            Text("Checking usage limits…")
                .font(.footnote)
                .foregroundStyle(WovenPalette.mutedForeground)
                .frame(maxWidth: .infinity, minHeight: 120)
        }
    }

    private func notice(_ title: String, detail: String) -> some View {
        VStack(spacing: 6) {
            Text(title).font(.headline)
            Text(detail)
                .font(.footnote)
                .foregroundStyle(WovenPalette.mutedForeground)
                .frame(maxWidth: 340)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
    }
}

private struct MobileUsageAccount: View {
    let account: UsageLimitAccount
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            ForEach(account.quotaWindows) { window in
                allowance(window.label,
                          value: window.usageKnown ? "\(Int(window.remainingPercent.rounded()))% left" : "Unavailable",
                          remaining: window.usageKnown ? window.remainingPercent / 100 : nil,
                          pace: window.usageKnown ? UsageLimitPace.remainingFraction(of: window, now: now) : nil,
                          detail: window.resetsAt.map { UsageFormat.resetText($0, now: now) } ?? window.resetDescription)
            }
            if let budget = account.providerBudget {
                let left = UsageFormat.money(budget.remainingMicros, currency: budget.currency)
                let used = UsageFormat.money(budget.usedMicros, currency: budget.currency)
                let total = UsageFormat.money(budget.limitMicros, currency: budget.currency)
                allowance(budget.period.map(UsageFormat.sentenceCase) ?? "Allowance",
                          value: "\(left) left", remaining: max(0, 100 - budget.usedPercent) / 100,
                          pace: nil, detail: "\(used) of \(total) used")
            }
            ForEach(account.details) { detail in
                figure(detail.label, value: detail.value)
                    .accessibilityElement(children: .combine)
            }
            if let error = account.refreshError {
                UsageErrorNotice(text: error)
            } else if account.quotaWindows.isEmpty, account.providerBudget == nil, account.details.isEmpty {
                Text("This provider didn’t report a limit.")
                    .font(.footnote)
                    .foregroundStyle(WovenPalette.mutedForeground)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                UsageProviderSwatch(provider: account.provider)
                Text(account.provider.usageName).font(.headline)
                if let plan = account.plan {
                    Text(plan).font(.subheadline).foregroundStyle(WovenPalette.mutedForeground)
                }
            }
            let label = account.accountLabel == account.provider.usageName ? "" : account.accountLabel
            Text([label, account.source].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.footnote)
                .foregroundStyle(WovenPalette.mutedForeground)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private func allowance(_ title: String, value: String, remaining: Double?, pace: Double?, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            figure(title, value: value)
            UsageLimitBar(remaining: remaining, pace: pace, color: account.provider.usageColor)
            if let detail {
                Text(detail).font(.caption.monospacedDigit()).foregroundStyle(WovenPalette.mutedForeground)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue([value, detail, pace.map { "\(UsageFormat.percent($0)) of the window left" }]
            .compactMap { $0 }.joined(separator: ", "))
    }

    private func figure(_ title: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
            Spacer(minLength: 0)
            Text(value).fontWeight(.semibold).monospacedDigit().multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }
}
