import Foundation

// The in-app browser's tabs, one set across the person's Macs, and the
// sign-ins its pages share (ARCHITECTURE: the in-app browser).

/// One tab of the in-app browser. Every Mac shows it; a Mac opens its page
/// when the tab is chosen there.
public struct BrowserTab: Codable, Sendable, Hashable, Identifiable {
  public var id: String
  public var url: String
  public var title: String
  /// The machine whose loopback the tab's `localhost` is.
  public var machineID: String
  /// The session whose agent opened it, if one did.
  public var sessionID: String?
  /// The Mac whose page last reported the tab's address; the server sets it.
  public var shownOn: String
  /// When it was opened, in milliseconds since 1970; the tab strip's order.
  public var openedAt: Int64

  public init(id: String, url: String, title: String, machineID: String, sessionID: String? = nil,
              shownOn: String = "", openedAt: Int64) {
    self.id = id
    self.url = url
    self.title = title
    self.machineID = machineID
    self.sessionID = sessionID
    self.shownOn = shownOn
    self.openedAt = openedAt
  }
}

/// Every browser tab. Only this Mac's own UI asks.
public struct ListBrowserTabs: Request {
  public static let method = "browser.tabs"
  public typealias Reply = [BrowserTab]
  public init() {}
}

/// Opens a tab, or records where it is now. Only this Mac's own UI asks.
public struct SaveBrowserTab: Request {
  public static let method = "browser.saveTab"
  public typealias Reply = BrowserTab
  public var tab: BrowserTab
  public init(tab: BrowserTab) { self.tab = tab }
}

/// Closes a tab on every Mac. Only this Mac's own UI asks.
public struct CloseBrowserTab: Request {
  public static let method = "browser.closeTab"
  public typealias Reply = Done
  public var id: String
  public init(id: String) { self.id = id }
}

/// A cookie as the browser holds it. Its value is a bearer credential: it
/// is never logged, shown, or given to an agent, and its description leaves
/// the value out.
public struct BrowserCookie: Codable, Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible,
  CustomReflectable {
  public var name: String
  public var value: String
  /// The cookie's domain as Chromium keeps it: a leading dot for a cookie
  /// sent to subdomains too, none for a host-only cookie.
  public var domain: String
  public var path: String
  public var secure: Bool
  public var httpOnly: Bool
  /// Chromium's `cef_cookie_same_site_t` and `cef_cookie_priority_t`.
  public var sameSite: Int
  public var priority: Int
  /// When it expires, in seconds since 1970; nil for a session cookie.
  public var expires: Double?

  public init(name: String, value: String, domain: String, path: String, secure: Bool, httpOnly: Bool,
              sameSite: Int = 0, priority: Int = 1, expires: Double? = nil) {
    self.name = name
    self.value = value
    self.domain = domain
    self.path = path
    self.secure = secure
    self.httpOnly = httpOnly
    self.sameSite = sameSite
    self.priority = priority
    self.expires = expires
  }

  /// What names one cookie: a new one with the same key replaces it.
  public struct Key: Codable, Sendable, Hashable {
    public var domain: String
    public var path: String
    public var name: String
    public init(domain: String, path: String, name: String) {
      self.domain = domain
      self.path = path
      self.name = name
    }
  }

  public var key: Key { Key(domain: domain, path: path, name: name) }

  /// Whether it belongs to a machine's own loopback (`isLoopbackHost`).
  /// Such cookies stay in the browser profile they were set in.
  public var isLoopback: Bool { isLoopbackHost(domain.hasPrefix(".") ? String(domain.dropFirst()) : domain) }

  /// Whether `other` is this cookie for sharing: an expiry a site keeps
  /// pushing back counts as changed only once it has moved by more than an
  /// hour, or a tenth of the time this one had left, so a sign-in that
  /// slides with every request is not sent again with every request.
  public func matches(_ other: BrowserCookie, now: Double) -> Bool {
    guard key == other.key, value == other.value, secure == other.secure, httpOnly == other.httpOnly,
          sameSite == other.sameSite, priority == other.priority else { return false }
    switch (expires, other.expires) {
    case (nil, nil): return true
    case (let mine?, let theirs?): return abs(mine - theirs) <= min(3600, max(0, mine - now) / 10)
    default: return false
    }
  }

  public var description: String { "cookie \(name) for \(domain)\(path)" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: ["key": key]) }
}

/// The sign-ins the browser shares on every Mac: the cookies sealed for this
/// Mac, except loopback ones. Refused while sign-in sync is off. Only this
/// Mac's own window asks.
public struct ListBrowserCookies: Request {
  public static let method = "browser.cookies"
  public typealias Reply = [BrowserCookie]
  /// The window's key (`BrowserSignIns`).
  public var key: String
  public init(key: String) { self.key = key }
}

/// A cookie the browser set, changed or removed (`cookie` nil). `was` is the
/// cookie this Mac last agreed on with its server, nil when there was none:
/// the change is kept only while the server still holds that, so a Mac that
/// has not yet heard of a newer sign-in does not undo it.
public struct BrowserCookieChange: Codable, Sendable, Hashable {
  public var key: BrowserCookie.Key
  public var cookie: BrowserCookie?
  public var was: BrowserCookie?

  public init(key: BrowserCookie.Key, cookie: BrowserCookie?, was: BrowserCookie?) {
    self.key = key
    self.cookie = cookie
    self.was = was
  }
}

/// Changes the browser made to cookies, for every Mac; loopback cookies are
/// left out. Answers what the Macs now share, as `ListBrowserCookies` does.
/// Refused while sign-in sync is off. Only this Mac's own window asks.
public struct SaveBrowserCookies: Request {
  public static let method = "browser.saveCookies"
  public typealias Reply = [BrowserCookie]
  public var key: String
  public var changes: [BrowserCookieChange]
  public init(key: String, changes: [BrowserCookieChange]) {
    self.key = key
    self.changes = changes
  }

  /// The most changes one request carries.
  public static let limit = 4096
}

/// Removes every shared sign-in, on every Mac. Only this Mac's own window asks.
public struct ClearBrowserCookies: Request {
  public static let method = "browser.clearCookies"
  public typealias Reply = Done
  public var key: String
  public init(key: String) { self.key = key }
}

/// Requests for sign-ins carry the window's key: a secret the server keeps in
/// the Keychain, which gives it only to Woven Matter's own signed program,
/// so another program of the same user cannot ask for them.
public enum BrowserSignIns {
  /// The synced setting that turns sign-in sync on or off; on when unset.
  public static let settingKey = "browser.signInSync"

  public static func enabled(_ value: JSONValue?) -> Bool { value?.bool ?? true }
}

extension BrowserSignIns {
  /// Compare the server's reply with each profile separately. For a key we
  /// just sent, the source may already have the new value, another profile
  /// may still have the old one, and the server may have rejected the edit.
  public static func updates(previous: [BrowserCookie.Key: BrowserCookie],
                             held: [BrowserCookie.Key: BrowserCookie],
                             submitted: Set<BrowserCookie.Key>,
                             observed: [BrowserCookie]?) -> (setting: [BrowserCookie], removing: [BrowserCookie.Key]) {
    var local = previous
    if let observed, !submitted.isEmpty {
      for key in submitted { local[key] = nil }
      for cookie in observed where submitted.contains(cookie.key) { local[cookie.key] = cookie }
    }
    return (held.values.filter { local[$0.key] != $0 }, local.keys.filter { held[$0] == nil })
  }
}
