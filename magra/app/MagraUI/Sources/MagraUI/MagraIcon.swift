// magra-v1 app leg: icons.
// One app icon ID per meaning, shared with the web sprite (#i-<id>, Material Symbols Rounded).
// On Apple platforms each ID resolves to an SF Symbol; on Android and the web, to its Material Symbol.
// An icon sits beside its word and never replaces it; it takes the colour of its text.

import SwiftUI

public enum MagraIcon: String, CaseIterable, Sendable {
    case layoutGrid = "layout-grid", receiptText = "receipt-text", graduationCap = "graduation-cap", users
    case chartColumn = "chart-column", shield, package, packageCheck = "package-check", clock
    case circleCheck = "circle-check", circleX = "circle-x", circlePlay = "circle-play", userCheck = "user-check"
    case award, calendar, calendarClock = "calendar-clock", poundSterling = "pound-sterling", wallet
    case mail, phone, mapPin = "map-pin", building2 = "building-2", chevronsUpDown = "chevrons-up-down"
    case chevronRight = "chevron-right", chevronLeft = "chevron-left", arrowRight = "arrow-right"
    case search, searchX = "search-x", filter, refreshCw = "refresh-cw", gitCompareArrows = "git-compare-arrows"
    case history, database, rows3 = "rows-3", logIn = "log-in", logOut = "log-out", user
    case usersRound = "users-round", userPlus = "user-plus", userMinus = "user-minus", userRoundX = "user-round-x"
    case idCard = "id-card", fingerprint, hash, tag, lock, eyeOff = "eye-off", shieldAlert = "shield-alert"
    case shieldX = "shield-x", triangleAlert = "triangle-alert", clockAlert = "clock-alert", fileText = "file-text"
    case layers, flag, briefcase, trash2 = "trash-2", sun, moon, settings

    /// The SF Symbol for this meaning (SF Symbols 5, iOS 17 / macOS 14 and later).
    public var systemName: String {
        switch self {
        case .layoutGrid: "square.grid.2x2"
        case .receiptText: "list.bullet.rectangle.portrait"
        case .graduationCap: "graduationcap"
        case .users: "person.2"
        case .chartColumn: "chart.bar"
        case .shield: "shield"
        case .package: "shippingbox"
        case .packageCheck: "archivebox"
        case .clock: "clock"
        case .circleCheck: "checkmark.circle"
        case .circleX: "xmark.circle"
        case .circlePlay: "play.circle"
        case .userCheck: "person.crop.circle.badge.checkmark"
        case .award: "rosette"
        case .calendar: "calendar"
        case .calendarClock: "calendar.badge.clock"
        case .poundSterling: "sterlingsign"
        case .wallet: "wallet.bifold"
        case .mail: "envelope"
        case .phone: "phone"
        case .mapPin: "mappin.and.ellipse"
        case .building2: "building.2"
        case .chevronsUpDown: "chevron.up.chevron.down"
        case .chevronRight: "chevron.forward"
        case .chevronLeft: "chevron.backward"
        case .arrowRight: "arrow.forward"
        case .search: "magnifyingglass"
        case .searchX: "exclamationmark.magnifyingglass"
        case .filter: "line.3.horizontal.decrease.circle"
        case .refreshCw: "arrow.clockwise"
        case .gitCompareArrows: "arrow.left.arrow.right"
        case .history: "clock.arrow.circlepath"
        case .database: "cylinder.split.1x2"
        case .rows3: "tablecells"
        case .logIn: "arrow.right.to.line"
        case .logOut: "rectangle.portrait.and.arrow.right"
        case .user: "person"
        case .usersRound: "person.3"
        case .userPlus: "person.badge.plus"
        case .userMinus: "person.badge.minus"
        case .userRoundX: "person.crop.circle.badge.xmark"
        case .idCard: "person.text.rectangle"
        case .fingerprint: "touchid"
        case .hash: "number"
        case .tag: "tag"
        case .lock: "lock"
        case .eyeOff: "eye.slash"
        case .shieldAlert: "exclamationmark.shield"
        case .shieldX: "xmark.shield"
        case .triangleAlert: "exclamationmark.triangle"
        case .clockAlert: "bell.badge"
        case .fileText: "doc.text"
        case .layers: "square.3.layers.3d"
        case .flag: "flag"
        case .briefcase: "briefcase"
        case .trash2: "trash"
        case .sun: "sun.max"
        case .moon: "moon"
        case .settings: "gearshape"
        }
    }

    /// The upstream Material Symbols Rounded name (Android, Flutter, web).
    public var materialName: String {
        switch self {
        case .packageCheck: "inventory_2"
        case .gitCompareArrows: "compare_arrows"
        case .refreshCw: "refresh"
        case .shieldX: "gpp_bad"
        case .shieldAlert: "gpp_maybe"
        case .userRoundX: "person_cancel"
        case .userMinus: "person_remove"
        case .userPlus: "person_add"
        case .logIn: "login"
        case .fingerprint: "fingerprint"
        case .database: "database"
        case .rows3: "table_rows"
        case .arrowRight: "arrow_forward"
        case .idCard: "badge"
        case .triangleAlert: "warning"
        case .lock: "lock"
        case .eyeOff: "visibility_off"
        case .trash2: "delete"
        case .package: "package_2"
        case .user: "person"
        case .history: "history"
        case .filter: "filter_alt"
        case .layoutGrid: "grid_view"
        case .receiptText: "receipt_long"
        case .graduationCap: "school"
        case .users: "group"
        case .chartColumn: "bar_chart"
        case .shield: "shield"
        case .chevronRight: "chevron_right"
        case .chevronLeft: "chevron_left"
        case .building2: "apartment"
        case .chevronsUpDown: "unfold_more"
        case .clock: "schedule"
        case .calendar: "calendar_today"
        case .calendarClock: "calendar_clock"
        case .mail: "mail"
        case .phone: "call"
        case .search: "search"
        case .searchX: "search_off"
        case .logOut: "logout"
        case .circleCheck: "check_circle"
        case .circleX: "cancel"
        case .circlePlay: "play_circle"
        case .userCheck: "person_check"
        case .award: "workspace_premium"
        case .poundSterling: "currency_pound"
        case .usersRound: "groups"
        case .mapPin: "location_on"
        case .clockAlert: "notification_important"
        case .sun: "light_mode"
        case .moon: "dark_mode"
        case .settings: "settings"
        case .hash: "tag"
        case .fileText: "description"
        case .layers: "layers"
        case .tag: "sell"
        case .flag: "flag"
        case .briefcase: "work"
        case .wallet: "account_balance_wallet"
        }
    }
}

public extension Image {
    /// An app icon by its magra ID.
    init(magra icon: MagraIcon) { self.init(systemName: icon.systemName) }
}

public extension Label where Title == Text, Icon == Image {
    /// A word with its icon before it.
    init(_ title: String, magra icon: MagraIcon) { self.init { Text(title) } icon: { Image(magra: icon) } }
}
