import SwiftUI

/// Five stars with half-star steps. Tap the left or right half of a star. VoiceOver adjusts by half a star.
struct HalfStarRatingView: View {
    let rating: Double?
    var onChange: (Double) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(1...Int(HalfStarRating.maximum), id: \.self) { star in
                Image(systemName: symbol(for: star))
                    .font(.title2)
                    .foregroundStyle(.yellow)
                    // Each star gets a 44 pt tap target (the HIG minimum). The star itself keeps its size.
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .overlay {
                        HStack(spacing: 0) {
                            Color.clear
                                .contentShape(Rectangle())
                                .onTapGesture { onChange(HalfStarRating.rating(forStar: star, isHalf: true)) }
                            Color.clear
                                .contentShape(Rectangle())
                                .onTapGesture { onChange(HalfStarRating.rating(forStar: star, isHalf: false)) }
                        }
                    }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Your rating")
        .accessibilityValue(HalfStarRating.accessibilityText(rating))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                onChange(HalfStarRating.adjusted(rating, by: 1))
            case .decrement:
                // Half a star down to no rating clears it. Below that there is nothing to change.
                guard HalfStarRating.snapped(rating) > 0 else { return }
                onChange(HalfStarRating.adjusted(rating, by: -1))
            @unknown default:
                break
            }
        }
        .sensoryFeedback(.selection, trigger: HalfStarRating.snapped(rating))
    }

    private func symbol(for star: Int) -> String {
        let value = HalfStarRating.snapped(rating)
        let full = Double(star)
        if value >= full { return "star.fill" }
        if value >= full - HalfStarRating.step { return "star.leadinghalf.filled" }
        return "star"
    }
}
