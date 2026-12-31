// Runs the test machine with Apple's Virtualization framework. usage: vm FOLDER KERNEL-ARGUMENTS
// FOLDER has vmlinuz, initrd and disk.raw. The console goes to FOLDER/serial.log.
import Foundation
import Virtualization

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
let config = VZVirtualMachineConfiguration()
config.cpuCount = Int(ProcessInfo.processInfo.environment["VM_CPUS"] ?? "2")!
config.memorySize = 3 << 30
let linux = VZLinuxBootLoader(kernelURL: folder.appendingPathComponent("vmlinuz"))
linux.initialRamdiskURL = folder.appendingPathComponent("initrd")
linux.commandLine = CommandLine.arguments[2]
config.bootLoader = linux
config.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: try VZDiskImageStorageDeviceAttachment(url: folder.appendingPathComponent("disk.raw"), readOnly: false))]
let network = VZVirtioNetworkDeviceConfiguration()
network.attachment = VZNATNetworkDeviceAttachment()
config.networkDevices = [network]
config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
serial.attachment = try VZFileSerialPortAttachment(url: folder.appendingPathComponent("serial.log"), append: false)
config.serialPorts = [serial]
try config.validate()

let machine = VZVirtualMachine(configuration: config)
machine.start { result in
    if case .failure(let error) = result { print("VM did not start: \(error)"); exit(1) }
    print("VM started")
}
RunLoop.main.run()
