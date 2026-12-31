// Runs a Linux disk image with Apple's Virtualization framework. usage: vm DISK SEED.iso SERIAL.log
import Foundation
import Virtualization

let path = CommandLine.arguments
func file(_ i: Int) -> URL { URL(fileURLWithPath: path[i]) }
let config = VZVirtualMachineConfiguration()
config.cpuCount = 3
config.memorySize = 4 << 30
let efi = VZEFIBootLoader()
efi.variableStore = try VZEFIVariableStore(creatingVariableStoreAt: file(1).appendingPathExtension("efi"), options: .allowOverwrite)
config.bootLoader = efi
config.storageDevices = [
    VZVirtioBlockDeviceConfiguration(attachment: try VZDiskImageStorageDeviceAttachment(url: file(1), readOnly: false)),
    VZVirtioBlockDeviceConfiguration(attachment: try VZDiskImageStorageDeviceAttachment(url: file(2), readOnly: true)),
]
let network = VZVirtioNetworkDeviceConfiguration()
network.attachment = VZNATNetworkDeviceAttachment()
config.networkDevices = [network]
config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
serial.attachment = try VZFileSerialPortAttachment(url: file(3), append: false)
config.serialPorts = [serial]
try config.validate()

let machine = VZVirtualMachine(configuration: config)
machine.start { result in
    if case .failure(let error) = result { print("VM did not start: \(error)"); exit(1) }
    print("VM started")
}
RunLoop.main.run()
