import Testing
import WovenProtocol

/// The three choices keep the Mac awake where they say, and a policy saved
/// as battery only reads as always.
@Test
func keepWorkingChoicesKeepTheMacAwakeWhereTheySay() {
  let never = IdleSleepPolicy(externalPower: false, batteryPower: false)
  let pluggedIn = IdleSleepPolicy(externalPower: true, batteryPower: false)
  let always = IdleSleepPolicy()
  let batteryOnly = IdleSleepPolicy(externalPower: false, batteryPower: true)
  #expect(!never.keepsAwake(onBattery: false) && !never.keepsAwake(onBattery: true))
  #expect(pluggedIn.keepsAwake(onBattery: false) && !pluggedIn.keepsAwake(onBattery: true))
  #expect(always.keepsAwake(onBattery: false) && always.keepsAwake(onBattery: true))
  #expect(batteryOnly.keepsAwake(onBattery: false) && batteryOnly.keepsAwake(onBattery: true))
}
