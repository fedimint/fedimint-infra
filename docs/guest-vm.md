# Guest VM on a runner

`modules/guest-vm.nix` runs one QEMU/KVM guest on a runner and treats it like
a rented VPS. This repository declares the slot: CPU, memory, disk, network
and whose keys the installer accepts. What runs inside is installed and
managed by the guest's owner over SSH, from their own configuration, which
does not have to live here.

| Guest | Host | Size | SSH |
|---|---|---|---|
| `agent-host-01` (elsirion's agent workers) | `runner-02` | 32 vCPU, 64 GiB, 500 GiB | `runner-02.dev.fedimint.org:2222` |

## What the host provides

- **Boot.** A blank disk, or the file `rescue` in the state directory, boots a
  NixOS installer from the host's store. Anything else boots from the disk
  through UEFI. The choice is made again at every guest boot.
- **Disk.** `/var/lib/guest-vm/<name>/disk.raw`, sparse, seen as `/dev/vda`
  with discard. Raising `diskSizeGib` grows it at the guest's next boot.
- **Network.** IPv4 only. The guest gets `10.88.0.2/30` by DHCP (gateway
  `10.88.0.1`, public resolvers) and reaches the internet through NAT. It
  cannot reach the host's own services, private address ranges or Docker
  networks. From outside, only the forwarded SSH port reaches it; containers
  on the host (CI jobs) cannot reach it at all.
- **Nested KVM.** `/dev/kvm` works inside the guest.
- **Priority.** `CPUWeight` 50, so CI jobs win when the host is saturated.
  Memory is not reserved; under memory pressure CI processes are killed
  before the guest.

A deploy of the host never restarts the guest. A changed definition (more
memory, a newer installer) applies the next time the guest boots.

## Trust

Root on the host can read the guest's disk and memory. That is every admin
of this repository, and in practice every CI job: `github-runner` is in the
`docker` group and a trusted Nix user. Keep only credentials in the guest
that this is acceptable for.

## Install

The installer accepts root with the keys in `authorizedKeys`, on the
forwarded port. With `nixos-anywhere`, from the flake that holds the guest's
configuration:

```sh
nixos-anywhere --flake .#agent-host-01 -p 2222 root@runner-02.dev.fedimint.org
```

`nixos-anywhere` partitions the disk and reboots; the guest then comes up
from its disk. Deploy later changes with
`NIX_SSHOPTS="-p 2222" nixos-rebuild switch --flake .#agent-host-01 --target-host root@runner-02.dev.fedimint.org`.

If the port is not reachable from outside, jump through the host instead:
`ssh -J root@runner-02.dev.fedimint.org root@10.88.0.2`.

The guest's configuration needs roughly this for the hardware:

```nix
{ modulesPath, ... }:
{
  imports = [ (modulesPath + "/profiles/qemu-guest.nix") ];

  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.kernelParams = [ "console=ttyS0,115200" ];
  boot.kernelModules = [ "kvm-amd" ];

  networking.useDHCP = true;
  services.openssh.enable = true;
  services.fstrim.enable = true; # hands freed blocks back to the host

  disko.devices.disk.main = {
    device = "/dev/vda";
    type = "disk";
    content = {
      type = "gpt";
      partitions = {
        ESP = {
          size = "1G";
          type = "EF00";
          content = {
            type = "filesystem";
            format = "vfat";
            mountpoint = "/boot";
          };
        };
        root = {
          size = "100%";
          content = {
            type = "filesystem";
            format = "ext4";
            mountpoint = "/";
          };
        };
      };
    };
  };
}
```

## Operate (as root on the host)

| Task | Command |
|---|---|
| Status, boot choice | `systemctl status guest-vm`, `journalctl -u guest-vm` |
| Serial console | `nix shell nixpkgs#socat -c socat -,raw,echo=0,escape=0x1d UNIX-CONNECT:/run/guest-vm/console.sock` (leave with `Ctrl-]`) |
| Console log of this boot | `/var/lib/guest-vm/<name>/console.log` |
| Clean shutdown | `systemctl stop guest-vm` (ACPI power button, 120 s) |
| Rescue | `touch /var/lib/guest-vm/<name>/rescue`, reboot the guest; remove the file to boot the disk again |
| Reinstall | boot the rescue installer and run `nixos-anywhere` again |

A reboot or `poweroff` inside the guest restarts it; only `systemctl stop`
keeps it off.
