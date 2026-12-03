import Foundation

@main struct GatewayBatteryTests {
    static func main() throws {
        func decode(_ features: [String], _ battery: [String: Any]?) throws -> GatewayBattery? {
            var payload: [String: Any] = ["features": features, "device_id": "test", "manage_devices": true]
            payload["battery"] = battery
            let data = try JSONSerialization.data(withJSONObject: payload)
            return try JSONDecoder().decode(BridgeCapabilities.self, from: data).gatewayBattery
        }
        let features = ["gateway_battery_v1"]
        let reading: [String: Any] = ["state": "onBattery", "percent": 19, "minutes": 29, "powermode": 2,
                                      "health": 100, "cycles": 428]
        let value = try decode(features, reading)
        precondition(value?.description == "On battery · 29m left" && value?.warning == true)
        precondition(value?.lowPower == false && value?.health == 100 && value?.cycles == 428)
        let desktop = try decode(features, nil)
        let old = try decode([], reading)
        precondition(desktop == nil && old == nil)
        for (state, label) in [("charging", "Charging"), ("charged", "Charged"),
                               ("pluggedIn", "Plugged in, not charging"), ("onBattery", "On battery")] {
            let result = try decode(features, ["state": state, "percent": 20, "lowpowermode": 1])
            precondition(result?.description == label && result?.lowPower == true && result?.warning == false)
        }
        print("Gateway battery passed")
    }
}
