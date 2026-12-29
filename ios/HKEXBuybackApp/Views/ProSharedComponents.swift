import SwiftUI

// MARK: - Reusable Pro UI Badges & Components

struct ProPillBadge: View {
    let text: String
    var color: Color = Color("AccentColor")

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(color.opacity(0.14))
            .foregroundColor(color)
            .clipShape(Capsule())
            .lineLimit(1)
    }
}

struct AlphaScoreRing: View {
    let score: Int?
    var size: CGFloat = 52

    private var color: Color {
        guard let s = score else { return .secondary }
        if s >= 75 { return .green }
        if s >= 55 { return Color("AccentColor") }
        if s >= 40 { return .orange }
        return .red
    }

    private var progress: CGFloat {
        guard let s = score else { return 0 }
        return CGFloat(min(100, max(0, s))) / 100.0
    }

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.secondary.opacity(0.18), lineWidth: size >= 56 ? 6 : 4)
            Circle()
                .trim(from: 0, to: progress)
                .stroke(color, style: StrokeStyle(lineWidth: size >= 56 ? 6 : 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
            VStack(spacing: -1) {
                Text(score.map(String.init) ?? "—")
                    .font(.system(size: size >= 56 ? 19 : 14, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.primary)
                if size >= 56 {
                    Text("Alpha")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: size, height: size)
    }
}

struct ProLockBannerCard: View {
    let title: String
    let subtitle: String
    let onUpgradeTap: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [Color.orange, Color(red: 0.90, green: 0.58, blue: 0.12)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 48, height: 48)
                Image(systemName: "crown.fill")
                    .font(.title3)
                    .foregroundColor(.white)
            }
            Text(title)
                .font(.headline.weight(.bold))
                .multilineTextAlignment(.center)
            Text(subtitle)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button(action: onUpgradeTap) {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                    Text("升級港股回購 Pro · HK$18/月起")
                        .fontWeight(.bold)
                }
                .font(.subheadline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color("AccentColor"))
                .foregroundColor(.white)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        )
    }
}

struct ProSectionHeader: View {
    let title: String
    var subtitle: String? = nil
    var trailingText: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline.weight(.bold))
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let trailingText, !trailingText.isEmpty {
                Text(trailingText)
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct MandateProgressBar: View {
    let exhaustionPct: Double
    let mandatePct: Double?

    private var color: Color {
        if exhaustionPct >= 80 { return .red }
        if exhaustionPct >= 50 { return .orange }
        return Color("AccentColor")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("10% 授權額度消耗")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(ProFormatter.decimalPctFromFraction(mandatePct, decimals: 2)) / 10.00%（\(String(format: "%.0f%%", min(100, max(0, exhaustionPct))))）")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundColor(color)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.16))
                    Capsule()
                        .fill(color)
                        .frame(width: geo.size.width * CGFloat(min(1.0, max(0.0, exhaustionPct / 100.0))))
                }
            }
            .frame(height: 8)
        }
    }
}

struct ProEmptyStateCard: View {
    let systemImage: String
    let title: String
    let message: String
    var buttonTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let buttonTitle, let action {
                Button(buttonTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 4)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

func fundingQualityColor(_ tag: String?) -> Color {
    guard let tag else { return .secondary }
    if tag.contains("現金牛") || tag.contains("充足") { return .green }
    if tag.contains("穩健") { return Color("AccentColor") }
    if tag.contains("借債") || tag.contains("警示") { return .red }
    return .secondary
}

func signedColor(_ value: Double?) -> Color {
    guard let v = value else { return .secondary }
    if v > 0 { return .green }
    if v < 0 { return .red }
    return .secondary
}
