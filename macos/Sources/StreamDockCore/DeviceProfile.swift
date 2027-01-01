/// Data for verified devices using the StreamDockProtocol packet family.
/// Display positions are zero-based indices in reading order.
public struct DeviceProfile: Sendable, Identifiable {
    struct USB: Sendable, Equatable {
        let vendorID, productID, usagePage: Int
    }

    struct DisplayKey: Sendable {
        let reportID, slot: UInt8
    }

    public struct Control: Sendable {
        public let position: Int
        let reportID: UInt8
        public let title, symbol: String
        let navigation: String?

        public var defaultTitle: String {
            navigation == "prev" ? "Previous" : navigation?.capitalized ?? "No Action"
        }
        public var assignment: String { navigation == nil ? defaultTitle : "\(defaultTitle) Page" }
    }

    public let id, name: String
    let usb: USB
    public let columns, keyPixelSize: Int
    let displayKeys: [DisplayKey]
    public var displayPositions: Range<Int> { displayKeys.indices }
    public let controls: [Control]
    public let rgbCount: Int
    public var supportsColor: Bool { rgbCount > 0 }
    public let supportsReset, supportsLEDBrightness: Bool

    public func control(at position: Int) -> Control? {
        controls.first { $0.position == position }
    }

    func fallback(at position: Int, binding: KeyConfiguration?) -> String? {
        binding == nil ? control(at: position)?.navigation : nil
    }

    func position(for reportID: UInt8) -> Int? {
        displayKeys.firstIndex { $0.reportID == reportID }
            ?? controls.first { $0.reportID == reportID }?.position
    }

    public static let m18 = DeviceProfile(
        id: "vsd-inside-m18", name: "VSD Inside M18",
        usb: USB(vendorID: 0x5548, productID: 0x1000, usagePage: 0xFFA0),
        columns: 5, keyPixelSize: 64,
        displayKeys: [11, 12, 13, 14, 15, 6, 7, 8, 9, 10, 1, 2, 3, 4, 5].enumerated().map {
            DisplayKey(reportID: UInt8($0.offset + 1), slot: UInt8($0.element))
        },
        controls: [
            Control(position: 15, reportID: 0x25, title: "Left", symbol: "chevron.up", navigation: "prev"),
            Control(position: 16, reportID: 0x30, title: "Center", symbol: "house", navigation: "first"),
            Control(position: 17, reportID: 0x31, title: "Right", symbol: "chevron.down", navigation: "next"),
        ],
        rgbCount: 24, supportsReset: true, supportsLEDBrightness: true
    )
    public static let supported = [m18]
}
