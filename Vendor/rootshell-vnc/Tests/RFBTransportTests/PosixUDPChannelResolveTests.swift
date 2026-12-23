import Darwin
import Network
import XCTest
@testable import RFBTransport

/// These tests check that the media socket resolves the peer addresses that a
/// TCP connection reports, including a Bonjour peer that carries its interface.
final class PosixUDPChannelResolveTests: XCTestCase {
    func testResolvesIPv4AddressWithInterfaceZone() throws {
        let storage = try XCTUnwrap(PosixUDPChannel.resolveHost("127.0.0.1%lo0"))
        XCTAssertEqual(Int32(storage.ss_family), AF_INET)
        var copy = storage
        let address = withUnsafePointer(to: &copy) {
            $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
        }
        XCTAssertEqual(address, inet_addr("127.0.0.1"))
    }

    func testResolvesPlainIPv4Address() throws {
        let storage = try XCTUnwrap(PosixUDPChannel.resolveHost("10.2.0.185"))
        XCTAssertEqual(Int32(storage.ss_family), AF_INET)
    }

    func testKeepsZoneOnLinkLocalIPv6Address() throws {
        let storage = try XCTUnwrap(PosixUDPChannel.resolveHost("fe80::1%lo0"))
        XCTAssertEqual(Int32(storage.ss_family), AF_INET6)
        var copy = storage
        let scope = withUnsafePointer(to: &copy) {
            $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_scope_id }
        }
        XCTAssertEqual(scope, if_nametoindex("lo0"))
    }
}

/// These tests check that the peer address read from a TCP connection is a
/// plain IPv4 address, also when the connection came from a Bonjour name.
final class TCPConnectionNumericHostTests: XCTestCase {
    func testDropsInterfaceFromIPv4Peer() throws {
        let address = try XCTUnwrap(IPv4Address("10.2.0.185%lo0"))
        XCTAssertEqual(address.debugDescription, "10.2.0.185%lo0")
        let host = TCPConnection.numericHost(from: .hostPort(host: .ipv4(address), port: 5900))
        XCTAssertEqual(host, "10.2.0.185")
    }

    func testKeepsPlainIPv4Peer() throws {
        let address = try XCTUnwrap(IPv4Address("10.2.0.185"))
        let host = TCPConnection.numericHost(from: .hostPort(host: .ipv4(address), port: 5900))
        XCTAssertEqual(host, "10.2.0.185")
    }
}
