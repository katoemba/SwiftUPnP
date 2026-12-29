//
//  UPnPServiceDefinitionTests.swift
//

import XCTest
import XMLCoder
@testable import SwiftUPnP

final class UPnPServiceDefinitionTests: XCTestCase {
    func testDecodesStandardAndVendorSpecificDataTypes() throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <scpd xmlns="urn:schemas-upnp-org:service-1-0">
          <specVersion>
            <major>1</major>
            <minor>0</minor>
          </specVersion>
          <actionList>
            <action>
              <name>SetCustomValue</name>
              <argumentList>
                <argument>
                  <name>InstanceID</name>
                  <direction>in</direction>
                  <relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable>
                </argument>
                <argument>
                  <name>CurrentValue</name>
                  <direction>out</direction>
                  <relatedStateVariable>VendorCustomVar</relatedStateVariable>
                </argument>
              </argumentList>
            </action>
          </actionList>
          <serviceStateTable>
            <stateVariable sendEvents="no">
              <name>A_ARG_TYPE_InstanceID</name>
              <dataType>ui4</dataType>
            </stateVariable>
            <stateVariable sendEvents="yes">
              <name>TransportState</name>
              <dataType>string</dataType>
              <allowedValueList>
                <allowedValue>STOPPED</allowedValue>
                <allowedValue>PLAYING</allowedValue>
              </allowedValueList>
            </stateVariable>
            <stateVariable sendEvents="no">
              <name>VendorCustomVar</name>
              <dataType>vendor.custom.type</dataType>
            </stateVariable>
          </serviceStateTable>
        </scpd>
        """

        let data = try XCTUnwrap(xml.data(using: .utf8))
        let definition = try XMLDecoder().decode(UPnPServiceDefinition.self, from: data)

        XCTAssertEqual(definition.specVersion.major, 1)
        XCTAssertEqual(definition.specVersion.minor, 0)

        let action = try XCTUnwrap(definition.actionList.action.first)
        XCTAssertEqual(action.name, "SetCustomValue")
        XCTAssertTrue(action.hasInput)
        XCTAssertTrue(action.hasOutput)
        XCTAssertEqual(action.inArguments.map(\.name), ["InstanceID"])
        XCTAssertEqual(action.outArguments.map(\.name), ["CurrentValue"])

        let variables = definition.serviceStateTable.stateVariable
        XCTAssertEqual(variables.count, 3)

        XCTAssertEqual(variables[0].dataType, .ui4)
        XCTAssertEqual(variables[0].swiftType, "UInt32")
        XCTAssertFalse(variables[0].useEnum)

        XCTAssertEqual(variables[1].dataType, .string)
        XCTAssertEqual(variables[1].swiftType, "TransportStateEnum")
        XCTAssertTrue(variables[1].useEnum)

        XCTAssertEqual(variables[2].dataType, .other("vendor.custom.type"))
        XCTAssertEqual(variables[2].dataType.rawValue, "vendor.custom.type")
        XCTAssertEqual(variables[2].swiftType, "String")
        XCTAssertFalse(variables[2].useEnum)
    }

    func testDataTypeRoundTripAndSwiftTypeMapping() {
        let standardCases: [(String, StateVariable.DataType, String)] = [
            ("ui1", .ui1, "UInt8"),
            ("ui2", .ui2, "UInt16"),
            ("ui4", .ui4, "UInt32"),
            ("i1", .i1, "Int8"),
            ("i2", .i2, "Int16"),
            ("i4", .i4, "Int32"),
            ("int", .int, "Int"),
            ("r4", .r4, "Float"),
            ("r8", .r8, "Double"),
            ("number", .number, "Double"),
            ("fixed.14.4", .fixed_14_4, "Double"),
            ("float", .float, "Float"),
            ("char", .char, "Character"),
            ("string", .string, "String"),
            ("date", .date, "String"),
            ("dateTime", .dateTime, "String"),
            ("dateTime.tz", .dateTime_tz, "String"),
            ("time", .time, "String"),
            ("time.tz", .time_tz, "String"),
            ("boolean", .boolean, "Bool"),
            ("bin.base64", .bin_base64, "Data"),
            ("bin.hex", .bin_hex, "Data"),
            ("uri", .uri, "String"),
            ("uuid", .uuid, "String")
        ]

        for (raw, expectedCase, expectedSwiftType) in standardCases {
            let decoded = StateVariable.DataType(rawValue: raw)
            XCTAssertEqual(decoded, expectedCase)
            XCTAssertEqual(decoded?.rawValue, raw)
            XCTAssertEqual(decoded?.swiftType, expectedSwiftType)
        }

        let unknown = StateVariable.DataType(rawValue: "x-samsung-custom")
        XCTAssertEqual(unknown, .other("x-samsung-custom"))
        XCTAssertEqual(unknown?.rawValue, "x-samsung-custom")
        XCTAssertEqual(unknown?.swiftType, "String")
    }
}
