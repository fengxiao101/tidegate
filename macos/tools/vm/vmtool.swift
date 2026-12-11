// vmtool — a headless macOS VM for testing the Mac layer, built only on
// Apple's Virtualization.framework and Apple's own restore image (IPSW).
//
//   vmtool install <bundle-dir> <file.ipsw>   restore macOS into a new VM
//   vmtool run     <bundle-dir>               boot it with no window
//
// Why it exists: pf needs root, and root on the owner's Mac needs a password
// nobody types for us. A VM is a whole second Mac that can be stranded,
// broken and thrown away.
//
// WATCH OUT: the network device gets a FIXED MAC address so the guest's DHCP
// lease can be found in /var/db/dhcpd_leases on the host. Two VMs from this
// tool running at once would collide.
import Foundation
import Virtualization

let guestMAC = "a2:1e:5a:00:00:27"

func die(_ message: String) -> Never {
    FileHandle.standardError.write(("vmtool: " + message + "\n").data(using: .utf8)!)
    exit(1)
}

struct Bundle {
    let root: URL
    var disk: URL { root.appendingPathComponent("Disk.img") }
    var aux: URL { root.appendingPathComponent("AuxiliaryStorage") }
    var model: URL { root.appendingPathComponent("HardwareModel") }
    var machine: URL { root.appendingPathComponent("MachineIdentifier") }
}

func configuration(_ bundle: Bundle, platform: VZMacPlatformConfiguration,
                   cpus: Int, memory: UInt64) throws -> VZVirtualMachineConfiguration {
    let config = VZVirtualMachineConfiguration()
    config.platform = platform
    config.bootLoader = VZMacOSBootLoader()
    config.cpuCount = cpus
    config.memorySize = memory

    // A display is required even though nothing will ever show it.
    let graphics = VZMacGraphicsDeviceConfiguration()
    graphics.displays = [VZMacGraphicsDisplayConfiguration(
        widthInPixels: 1440, heightInPixels: 900, pixelsPerInch: 80)]
    config.graphicsDevices = [graphics]

    let disk = try VZDiskImageStorageDeviceAttachment(url: bundle.disk, readOnly: false)
    config.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: disk)]

    // NAT, not bridged: bridged needs a restricted entitlement, and NAT keeps
    // the guest off the owner's real network.
    let net = VZVirtioNetworkDeviceConfiguration()
    net.attachment = VZNATNetworkDeviceAttachment()
    net.macAddress = VZMACAddress(string: guestMAC)!
    config.networkDevices = [net]

    config.keyboards = [VZUSBKeyboardConfiguration()]
    config.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
    try config.validate()
    return config
}

final class Watcher: NSObject, VZVirtualMachineDelegate {
    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        print("vmtool: guest stopped")
        exit(0)
    }
    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        die("guest stopped with error: \(error)")
    }
}

var keep: [AnyObject] = []

func install(_ bundle: Bundle, ipsw: URL) {
    try? FileManager.default.createDirectory(at: bundle.root, withIntermediateDirectories: true)
    VZMacOSRestoreImage.load(from: ipsw) { result in
        DispatchQueue.main.async {
            let image: VZMacOSRestoreImage
            switch result {
            case .success(let loaded): image = loaded
            case .failure(let error): die("cannot load \(ipsw.path): \(error)")
            }
            guard let req = image.mostFeaturefulSupportedConfiguration else {
                die("this host cannot run the macOS in \(ipsw.lastPathComponent)")
            }
            guard req.hardwareModel.isSupported else { die("hardware model unsupported") }
            print("vmtool: restore image macOS \(image.operatingSystemVersion.majorVersion)."
                  + "\(image.operatingSystemVersion.minorVersion) build \(image.buildVersion)")

            do {
                // Sparse: 64 GB of address space, only what is written uses disk.
                FileManager.default.createFile(atPath: bundle.disk.path, contents: nil)
                let handle = try FileHandle(forWritingTo: bundle.disk)
                try handle.truncate(atOffset: 64 * 1024 * 1024 * 1024)
                try handle.close()

                let platform = VZMacPlatformConfiguration()
                platform.hardwareModel = req.hardwareModel
                platform.auxiliaryStorage = try VZMacAuxiliaryStorage(
                    creatingStorageAt: bundle.aux, hardwareModel: req.hardwareModel, options: [])
                let machine = VZMacMachineIdentifier()
                platform.machineIdentifier = machine
                try req.hardwareModel.dataRepresentation.write(to: bundle.model)
                try machine.dataRepresentation.write(to: bundle.machine)

                let cpus = max(4, req.minimumSupportedCPUCount)
                let memory = max(UInt64(6) << 30, req.minimumSupportedMemorySize)
                let vm = VZVirtualMachine(configuration: try configuration(
                    bundle, platform: platform, cpus: cpus, memory: memory))
                let installer = VZMacOSInstaller(virtualMachine: vm, restoringFromImageAt: ipsw)
                keep.append(vm); keep.append(installer)

                var last = -1
                let timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in
                    let pct = Int(installer.progress.fractionCompleted * 100)
                    if pct != last { print("vmtool: installing \(pct)%"); last = pct }
                }
                keep.append(timer)
                installer.install { result in
                    switch result {
                    case .success: print("vmtool: install complete"); exit(0)
                    case .failure(let error): die("install failed: \(error)")
                    }
                }
            } catch {
                die("setup failed: \(error)")
            }
        }
    }
}

func run(_ bundle: Bundle) {
    guard let modelData = try? Data(contentsOf: bundle.model),
          let model = VZMacHardwareModel(dataRepresentation: modelData),
          let machineData = try? Data(contentsOf: bundle.machine),
          let machine = VZMacMachineIdentifier(dataRepresentation: machineData)
    else { die("\(bundle.root.path) is not an installed VM bundle") }

    let platform = VZMacPlatformConfiguration()
    platform.hardwareModel = model
    platform.machineIdentifier = machine
    platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: bundle.aux)

    do {
        let vm = VZVirtualMachine(configuration: try configuration(
            bundle, platform: platform, cpus: 4, memory: UInt64(6) << 30))
        let watcher = Watcher()
        vm.delegate = watcher
        keep.append(vm); keep.append(watcher)

        // SIGTERM asks the guest to shut down, as a power button would, so
        // the guest's disk is left consistent.
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler {
            print("vmtool: SIGTERM — asking the guest to shut down")
            try? vm.requestStop()
        }
        term.resume()
        keep.append(term)

        vm.start { result in
            switch result {
            case .success: print("vmtool: guest started (MAC \(guestMAC))")
            case .failure(let error): die("start failed: \(error)")
            }
        }
    } catch {
        die("configuration failed: \(error)")
    }
}

let args = CommandLine.arguments
guard args.count >= 3 else { die("usage: vmtool install <bundle> <ipsw> | run <bundle>") }
let bundle = Bundle(root: URL(fileURLWithPath: args[2]))
switch args[1] {
case "install":
    guard args.count == 4 else { die("usage: vmtool install <bundle> <ipsw>") }
    install(bundle, ipsw: URL(fileURLWithPath: args[3]))
case "run":
    run(bundle)
default:
    die("unknown command \(args[1])")
}
setvbuf(stdout, nil, _IOLBF, 0)
RunLoop.main.run()
