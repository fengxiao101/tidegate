# vmtool — a headless macOS VM from Apple's restore image

Not part of the blocker. A test tool, kept because it works as far as it goes.

```bash
swiftc -swift-version 5 -O vmtool.swift -o vmtool
codesign --sign - --entitlements vm.entitlements --force vmtool
./vmtool install ./my-vm ~/Downloads/UniversalMac_*.ipsw    # ~10 min, headless
./vmtool run ./my-vm                                        # boots with no window
```

**What works:** restoring macOS into a VM and booting it, with no GUI, using
only Apple's Virtualization framework and Apple's own IPSW.

**What does not, yet:** getting a shell in the guest. A fresh install boots
into Setup Assistant, which wants a person; enabling SSH by editing the guest
disk beforehand fails because launchd rewrites its override file at first
boot. Details, and what was tried: `docs/05-roadmap.md`, D13. Until someone
solves that, use VirtualBuddy (a GUI) for the Mac test in `docs/03`.

Needs Apple Silicon. The network device has a fixed MAC address, so run one VM
at a time.
