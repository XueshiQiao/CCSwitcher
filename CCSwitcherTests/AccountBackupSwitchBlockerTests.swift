import XCTest
import Foundation

/// Whether a stored backup may be written into the live keychain item
/// (issue #57: a switch to a login whose refresh token had ended reported
/// success, then signed the CLI out).
final class AccountBackupSwitchBlockerTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 86_400

    private func ms(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }

    /// A backup shaped like the CLI's keychain item. `loginEndsIn` and
    /// `accessExpiresIn` are seconds from `now`; nil leaves the field out.
    private func backup(
        accessToken: String = "access-token",
        refreshToken: String = "refresh-token",
        accessExpiresIn: TimeInterval? = 3600,
        loginEndsIn: TimeInterval? = 30 * 86_400,
        rawLoginEnd: Any? = nil
    ) throws -> AccountBackup {
        var oauth: [String: Any] = [
            "accessToken": accessToken,
            "refreshToken": refreshToken,
            "scopes": ["user:inference", "user:profile"],
            "subscriptionType": "pro",
        ]
        if let accessExpiresIn { oauth["expiresAt"] = ms(now.addingTimeInterval(accessExpiresIn)) }
        if let loginEndsIn { oauth["refreshTokenExpiresAt"] = ms(now.addingTimeInterval(loginEndsIn)) }
        if let rawLoginEnd { oauth["refreshTokenExpiresAt"] = rawLoginEnd }
        let data = try JSONSerialization.data(withJSONObject: ["claudeAiOauth": oauth])
        return AccountBackup(token: String(decoding: data, as: UTF8.self), oauthAccount: [:])
    }

    func testHealthyBackupIsNotBlocked() throws {
        XCTAssertNil(try backup().switchBlocker(deadRefreshTokens: [], now: now))
    }

    /// An expired ACCESS token is routine: the CLI renews it right after the switch.
    func testExpiredAccessTokenAloneIsNotBlocked() throws {
        let b = try backup(accessExpiresIn: -2 * day)
        XCTAssertNil(b.switchBlocker(deadRefreshTokens: [], now: now))
    }

    func testLoginPastItsEndIsBlocked() throws {
        let b = try backup(accessExpiresIn: -70 * day, loginEndsIn: -70 * day)
        XCTAssertEqual(b.switchBlocker(deadRefreshTokens: [], now: now), .loginEnded)
    }

    func testLoginEndingSoonIsStillAllowed() throws {
        let b = try backup(loginEndsIn: 60)
        XCTAssertNil(b.switchBlocker(deadRefreshTokens: [], now: now))
    }

    /// Older logins carry no `refreshTokenExpiresAt`; they must keep switching.
    func testBackupWithoutLoginEndIsAllowed() throws {
        let b = try backup(loginEndsIn: nil)
        XCTAssertNil(b.loginEndsAt)
        XCTAssertNil(b.switchBlocker(deadRefreshTokens: [], now: now))
    }

    func testNonsenseLoginEndIsIgnored() throws {
        XCTAssertNil(try backup(loginEndsIn: nil, rawLoginEnd: 0).loginEndsAt)
        XCTAssertNil(try backup(loginEndsIn: nil, rawLoginEnd: -5).loginEndsAt)
        XCTAssertNil(try backup(loginEndsIn: nil, rawLoginEnd: "soon").loginEndsAt)
    }

    /// Same rule as the CLI: an access token outliving the login end by more
    /// than three days means the end date is stale, so it is not trusted.
    func testStaleLoginEndIsIgnored() throws {
        let b = try backup(accessExpiresIn: 5 * day, loginEndsIn: -day)
        XCTAssertNil(b.loginEndsAt)
        XCTAssertNil(b.switchBlocker(deadRefreshTokens: [], now: now))
    }

    func testLoginEndIsReadAsMilliseconds() throws {
        let end = now.addingTimeInterval(10 * day)
        let b = try backup(loginEndsIn: 10 * day)
        XCTAssertEqual(b.loginEndsAt!.timeIntervalSince1970, end.timeIntervalSince1970, accuracy: 0.001)
    }

    func testRejectedRefreshTokenIsBlocked() throws {
        let b = try backup(refreshToken: "dead-token")
        let dead: Set = [AccountBackup.fingerprint(ofRefreshToken: "dead-token")]
        XCTAssertEqual(b.switchBlocker(deadRefreshTokens: dead, now: now), .refreshRejected)
    }

    /// Re-authenticating stores a new refresh token; the old rejection must not stick.
    func testNewRefreshTokenAfterReauthIsAllowed() throws {
        let b = try backup(refreshToken: "fresh-token")
        let dead: Set = [AccountBackup.fingerprint(ofRefreshToken: "dead-token")]
        XCTAssertNil(b.switchBlocker(deadRefreshTokens: dead, now: now))
    }

    func testEmptySecretsAreBlockedFirst() throws {
        let b = try backup(accessToken: "", refreshToken: "", loginEndsIn: -day)
        XCTAssertEqual(b.switchBlocker(deadRefreshTokens: [], now: now), .noSecret)
        XCTAssertNil(b.refreshToken)
    }

    func testFingerprintDoesNotContainTheToken() {
        let fp = AccountBackup.fingerprint(ofRefreshToken: "secret-refresh-token")
        XCTAssertEqual(fp.count, 64)
        XCTAssertFalse(fp.contains("secret"))
    }
}
