import Foundation
@testable import Dustjacket

/// Spines transcribed by hand from real shelf photos (a used bookstore, 2026-10-31), in the shape the
/// Private Cloud Compute reading returns. Positions count only the legible spines, left to right. Use them to
/// test matching, wishlist hits and placement, and as the ground truth when comparing the model's reading in
/// the spike (docs/AI_RECOMMENDATIONS.md, Phase 0).
enum ShelfFixtures {
    private static func spines(row: Int, _ entries: [(String, String?)]) -> [SpineGuess] {
        entries.enumerated().map { index, entry in
            SpineGuess(title: entry.0, author: entry.1, shelfRow: row, position: index + 1, confidence: .high)
        }
    }

    /// IMG_5492: "Money / Business", top shelf.
    static let moneyBusinessTopShelf: [SpineGuess] = spines(row: 1, [
        ("The Heart of a Leader", "Ken Blanchard"),
        ("The Board and the CEO", nil),
        ("Your Money or Your Man", "Michelle Singletary"),
        ("Have We Met?", nil),
        ("Crush Your Career", "Jeremy Fyke"),
        ("Work, Love, Pray", "Diane Paddison"),
        ("Leadership", "Rudolph Giuliani"),
        ("Momentum", nil),
        ("The 4 Elements of Success", nil),
        ("Love Your Work", nil),
        ("Tax-Free Income for Life", "David McKnight"),
        ("Creating a Productive Selling Zone", nil),
        ("Business for the Glory of God", "Wayne Grudem"),
        ("The Greatest Success in the World", "Og Mandino"),
        ("Treat Me Like a Customer", "Upkins"),
        ("The Sacredness of Secular Work", "Jordan Raynor"),
        ("Difficult Conversations", nil),
        ("Leadership and Self-Deception", "The Arbinger Institute"),
        ("Rhinoceros Success", "Scott Alexander"),
        ("Rigged", "Ben Mezrich"),
        ("Revolution", "George Barna"),
        ("The Greatest Salesman in the World", "Og Mandino"),
        ("Winning Ways", "Dick Lyles"),
        ("Encouraging the Heart", nil),
        ("Made in America", "Sam Walton"),
        ("Find Balance in an Unbalanced World", "Dave Braun"),
        ("The One Minute Manager", "Kenneth Blanchard"),
        ("The Five Dysfunctions of a Team", "Patrick Lencioni"),
        ("The First 90 Days", "Watkins"),
        ("Mental Toughness", nil),
        ("How to Make People Like You in 90 Seconds or Less", nil),
        ("Creating Magic", "Lee Cockerell"),
        ("Moms Mean Business", nil),
        ("True Wealth", "Ken Honda"),
        ("The Eternity Portfolio", "Gotthardt"),
        ("More Than a Hobby", "Green"),
        ("Jesus, CEO", "Laurie Beth Jones"),
        ("Think and Grow Rich", "Napoleon Hill"),
        ("Say Yes to No Debt", nil),
        ("The Servant Leader", "James A. Autry"),
        ("The Number", "Lee Eisenberg"),
        ("Getting Past No", nil),
        ("The Book on Leadership", "MacArthur"),
        ("Contagious", "Jonah Berger"),
        ("Getting Things Done", "David Allen"),
        ("Getting Things Done", "David Allen"),
    ])

    /// IMG_5490: "Self Help", second shelf.
    static let selfHelpSecondShelf: [SpineGuess] = spines(row: 2, [
        ("Healing the Wounds of Sexual Addiction", "Laaser"),
        ("The Secret of Recovery", "Jeff Finlin"),
        ("Out of the Shadows", "Patrick Carnes"),
        ("The Sun Does Shine", "Anthony Ray Hinton"),
        ("Heartwounds", nil),
        ("Emotional Alchemy", nil),
        ("Karma and Chaos", "Paul R. Fleischman"),
        ("You Can Heal Your Life", "Louise L. Hay"),
        ("Lost Connections", "Johann Hari"),
        ("Beyond Boundaries", "Townsend"),
        ("Compulsive Overeater", "Bill B."),
        ("The Bondage Breaker", "Anderson"),
        ("Super Brain", "Deepak Chopra"),
        ("Healing the Shame That Binds You", "John Bradshaw"),
        ("Finding Flow", "Csikszentmihalyi"),
        ("Subliminal", "Leonard Mlodinow"),
        ("One Day My Soul Just Opened Up", "Iyanla Vanzant"),
        ("Who Moved My Cheese?", "Spencer Johnson"),
        ("Forgiveness Is a Choice", "Enright"),
        ("All I Really Need to Know I Learned in Kindergarten", "Robert Fulghum"),
        ("Help in a Hurry", nil),
        ("Yearnings", "Irwin Kula"),
        ("Drink", "Ann Dowsett Johnston"),
        ("Boundaries", "Cloud & Townsend"),
        ("Boundaries", "Cloud & Townsend"),
        ("The 5 Second Rule", "Mel Robbins"),
        ("Splashes of Joy in the Cesspools of Life", "Barbara Johnson"),
        ("Pack Up Your Gloomees in a Great Big Box", "Barbara Johnson"),
    ])

    /// IMG_5517: "Syfy / Fantasy", top shelf, right half. Star Trek spines print the series; the rest are decoys.
    static let sciFiTopShelf: [SpineGuess] = {
        let entries: [(String, String?, String?)] = [
            ("Child of Thunder", "Mickey Zucker Reichert", nil),
            ("Chains of Command", "W. A. McCay and E. L. Flood", "Star Trek: The Next Generation"),
            ("Q-Strike", "Greg Cox", "Star Trek: The Q Continuum"),
            ("Nightshade", "Laurell K. Hamilton", "Star Trek: The Next Generation"),
            ("Q-in-Law", "Peter David", "Star Trek: The Next Generation"),
            ("Ghost Ship", "Diane Carey", "Star Trek: The Next Generation"),
            ("The Outcast", "Louise Cooper", nil),
            ("The Best of Trek", nil, nil),
            ("Boogeymen", "Mel Gilden", "Star Trek: The Next Generation"),
            ("Perchance to Dream", "Howard Weinstein", "Star Trek: The Next Generation"),
            ("Fires of Nuala", "Katharine Eliska Kimbriel", nil),
            ("Ghost-Walker", "Barbara Hambly", "Star Trek"),
            ("The Med Series", "Murray Leinster", nil),
            ("Grounded", "David Bischoff", "Star Trek: The Next Generation"),
            ("A Call to Darkness", "Michael Jan Friedman", "Star Trek: The Next Generation"),
            ("The Romulan Prize", "Simon Hawke", "Star Trek: The Next Generation"),
            ("A Rock and a Hard Place", "Peter David", "Star Trek: The Next Generation"),
            ("Beauty", nil, nil),
            ("Dead Until Dark", "Charlaine Harris", nil),
        ]
        return entries.enumerated().map { index, entry in
            SpineGuess(title: entry.0, author: entry.1, shelfRow: 1, position: index + 1, confidence: .high, seriesText: entry.2)
        }
    }()

    /// IMG_2015 (2026-10-31): "Pre-Teen / Young Adult", the right end of the top shelf, read the way the shelf
    /// model should report it. Five spines carry the red "American Girl" logo; one of them shows no title.
    /// Positions count back from the shelf's right end (York is last), so "from the right" directions are exact.
    static let americanGirlShelf: [SpineGuess] = {
        let entries: [(title: String, author: String?, series: String?)] = [
            ("Here Lies a Ghost", nil, nil),
            ("Smashed Potatoes and Other Thanksgiving Disasters", "Murphy", nil),
            ("The Black Stallion and the Shape-shifter", "Farley", nil),
            ("The Adventures of Captain Underpants", "Pilkey", nil),
            ("Swimming with Dolphins", "Paddock", nil),
            ("Fight to the Finish", nil, nil),
            ("Falling Short", "Cisneros", nil),
            ("Let the Burping Begin", "Krulik", "George Brown, Class Clown"),
            ("Ida B", "Hannigan", nil),
            ("Meet Molly", nil, "American Girl"),
            ("Brave Emily", nil, "American Girl"),
            ("Meet Felicity", nil, "American Girl"),
            ("A Smart Girl's Guide: Friendship Troubles", nil, "American Girl"),
            ("Unreadable spine", nil, "American Girl"),
            ("Self-Care for Black Women", "Adeoto", nil),
            ("Wishtree", "Applegate", nil),
            ("Maleficent: Mistress of Evil", "Rudnick", "Disney"),
            ("The Ruby Code", nil, nil),
            ("York: The Shadow Cipher", "Ruby", nil),
        ]
        let total = 95  // legible spines on the whole shelf, counted from the photo
        var guesses = entries.enumerated().map { index, entry in
            SpineGuess(title: entry.title, author: entry.author, shelfRow: 1,
                       position: total - entries.count + index + 1, confidence: .high, seriesText: entry.series)
        }
        // The two shelves below, so the reading has three rows like the photo.
        guesses.append(SpineGuess(title: "Swindle", author: "Korman", shelfRow: 2, position: 40))
        guesses.append(SpineGuess(title: "The Book Thief", author: "Zusak", shelfRow: 3, position: 30))
        return guesses
    }()
}
