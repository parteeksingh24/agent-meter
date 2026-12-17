import Combine
import ServiceManagement

/// The part of `SMAppService` Open at login uses, so tests can stand in for the system's login items
protocol LoginItemService {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginItemService {}

/// Customize's Open at login switch, backed by the app's own login item. macOS owns the setting: the switch reads
/// it on appear and after every change, and someone can turn it off in System Settings at any time
@MainActor
final class OpenAtLogin: ObservableObject {
    enum State: Equatable {
        case off
        case on
        /// Registered, but macOS holds it for your approval in System Settings › General › Login Items, so the app
        /// won't open at login until you allow it there
        case needsApproval
    }

    @Published private(set) var state: State = .off
    /// The last change didn't take, such as an unsigned build that macOS refuses
    @Published private(set) var changeFailed = false
    private let service: LoginItemService

    init(service: LoginItemService = SMAppService.mainApp) {
        self.service = service
        refresh()
    }

    /// `notFound` means macOS has no login item for this app, which reads as off
    static func state(_ status: SMAppService.Status) -> State {
        switch status {
        case .enabled: .on
        case .requiresApproval: .needsApproval
        case .notRegistered, .notFound: .off
        @unknown default: .off
        }
    }

    /// The switch is on whenever the app is registered, including while approval waits
    var isOn: Bool { state != .off }

    func refresh() {
        state = Self.state(service.status)
    }

    func set(_ on: Bool) {
        do {
            if on { try service.register() } else { try service.unregister() }
            changeFailed = false
        } catch {
            changeFailed = true
        }
        refresh()
    }

    func openLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
