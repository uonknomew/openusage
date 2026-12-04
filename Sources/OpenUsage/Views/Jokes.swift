import Foundation

/// One-liners sprinkled through the panel. Every view picks a fresh one each time the panel opens.
enum Jokes {
    static let footer = [
        "Burning tokens since breakfast", "Powered by other people's GPUs", "Your accountant can never see this",
        "Touch grass (after this prompt)", "Certified prompt goblin", "Tokens are temporary, regret is forever",
        "100% organic, free-range usage", "Sleep is a token you never spend", "Ctrl+C your way to greatness",
        "No thoughts, just context windows",
    ]
    static let holdHint = [
        "Hover to see the damage", "Hover if you dare", "Hover to see your crimes", "Hover. Don't look away.",
        "Hover to see who's paying", "Hover for the receipts",
    ]
    static let resetTitle = [
        "Get back to work, clanker", "Wake the clanker up", "Unleash the clanker", "Clanker, back in the mines",
        "Refill the robot", "Feed the machine",
    ]
    static let locked = [
        "Not tired yet", "Still has juice", "Clanker is fine, chill", "Earn it first", "Locked. Go prompt harder",
    ]
    static func pick(_ pool: [String], _ seed: Int) -> String { pool[abs(seed) % pool.count] }
}
