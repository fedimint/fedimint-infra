# One disk-booted QEMU/KVM guest on this host, rented out like a VPS: this
# module declares the slot (CPU, memory, disk, network, who may log into the
# installer), not what runs inside. The guest's operating system is installed
# and managed by its owner over SSH, from their own configuration.
# See docs/guest-vm.md.
#
# Boot: while the disk has no partition table, or the file `rescue` exists in
# the state directory, the guest boots a NixOS installer from the host's
# store (root login with `authorizedKeys` only). Otherwise it boots from its
# disk through UEFI. A guest reboot ends qemu (`-no-reboot`) and systemd
# starts it again, so the choice is made afresh on every boot.
#
# Network: a routed tap, no bridge. The guest gets `guestAddress` by DHCP,
# reaches the internet through NAT, and is reached on `sshPort` of the host.
# It cannot reach the host's own services, the private ranges (Docker's
# networks among them) or IPv6, and containers on the host cannot reach it.
# The rules live in nftables tables of their own, on hooks that run before
# the iptables ones: Docker re-inserts its jumps at the top of FORWARD
# whenever it starts, so a position in that chain is not stable, while a
# drop here is final wherever Docker's rules sit.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.guest-vm;

  user = "guest-vm";
  stateDir = "/var/lib/guest-vm/${cfg.name}";
  runDir = "/run/guest-vm";
  tap = "guestvm0";
  hostAddress = "10.88.0.1";
  guestAddress = "10.88.0.2";
  prefixLength = 30;
  subnet = "10.88.0.0/30";
  mac = "02:67:76:6d:00:01";

  installer = import "${pkgs.path}/nixos/lib/eval-config.nix" {
    system = null;
    modules = [
      "${pkgs.path}/nixos/modules/installer/netboot/netboot-minimal.nix"
      {
        nixpkgs.pkgs = pkgs;
        networking.hostName = "${cfg.name}-installer";
        # A ramdisk has no state to migrate and no pool to import.
        system.stateVersion = lib.trivial.release;
        boot.zfs.forceImportRoot = false;
        boot.kernelParams = [ "console=ttyS0,115200" ];
        users.users.root.openssh.authorizedKeys.keys = cfg.authorizedKeys;
        services.openssh.settings = {
          PasswordAuthentication = false;
          KbdInteractiveAuthentication = false;
        };
      }
    ]
    ++ cfg.installerModules;
  };
  installerBuild = installer.config.system.build;
  installerCmdline = "init=${installerBuild.toplevel}/init ${toString installer.config.boot.kernelParams}";

  start = pkgs.writeShellScript "guest-vm-start" ''
    set -euo pipefail
    export PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.util-linux
      ]
    }

    disk=${stateDir}/disk.raw
    size=$((${toString cfg.diskSizeGib} * 1024 * 1024 * 1024))
    # Sparse, and only ever grown: a smaller `diskSizeGib` leaves it alone.
    if [ ! -e "$disk" ] || [ "$(stat -c %s "$disk")" -lt "$size" ]; then
      truncate -s "$size" "$disk"
    fi
    if [ ! -e ${stateDir}/OVMF_VARS.fd ]; then
      install -m 0600 ${pkgs.OVMF.fd}/FV/OVMF_VARS.fd ${stateDir}/OVMF_VARS.fd
    fi

    boot=()
    if [ -e ${stateDir}/rescue ]; then
      echo "guest-vm: booting the installer (rescue flag)"
      installer=1
    elif [ -z "$(blkid -p -o value -s PTTYPE "$disk" 2>/dev/null || true)" ]; then
      echo "guest-vm: booting the installer (blank disk)"
      installer=1
    else
      echo "guest-vm: booting from disk"
      installer=
    fi
    if [ -n "$installer" ]; then
      boot=(
        -kernel ${installerBuild.kernel}/${installer.config.system.boot.loader.kernelFile}
        -initrd ${installerBuild.netbootRamdisk}/initrd
        -append ${lib.escapeShellArg installerCmdline}
      )
    fi

    exec ${lib.getExe' pkgs.qemu_kvm "qemu-system-x86_64"} \
      -name ${cfg.name} \
      -nodefaults -display none -no-reboot \
      -machine q35,accel=kvm \
      -cpu host \
      -smp ${toString cfg.cpus} \
      -m ${toString cfg.memoryMib} \
      -drive if=pflash,format=raw,readonly=on,file=${pkgs.OVMF.fd}/FV/OVMF_CODE.fd \
      -drive if=pflash,format=raw,file=${stateDir}/OVMF_VARS.fd \
      -drive if=none,id=root,file="$disk",format=raw,cache=none,aio=native,discard=unmap,detect-zeroes=unmap \
      -device virtio-blk-pci,drive=root,bootindex=1 \
      -netdev tap,id=net0,ifname=${tap},script=no,downscript=no,vhost=on \
      -device virtio-net-pci,netdev=net0,mac=${mac} \
      -device virtio-rng-pci \
      -chardev socket,id=console,path=${runDir}/console.sock,server=on,wait=off,logfile=${stateDir}/console.log \
      -serial chardev:console \
      -monitor unix:${runDir}/monitor.sock,server=on,wait=off \
      "''${boot[@]}"
  '';

  # ACPI power button, then wait: systemd kills what is left as soon as
  # ExecStop returns.
  stop = pkgs.writeShellScript "guest-vm-stop" ''
    export PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.socat
      ]
    }
    [ -n "''${MAINPID-}" ] || exit 0
    echo system_powerdown | socat - UNIX-CONNECT:${runDir}/monitor.sock >/dev/null 2>&1 || exit 0
    for _ in $(seq 120); do
      [ -e "/proc/$MAINPID" ] || exit 0
      sleep 1
    done
    echo "guest-vm: the guest ignored the power button for 120 s, killing it" >&2
  '';

  # `table x {}` then `delete table x` makes a reload idempotent in one
  # atomic `nft -f`.
  ruleset = pkgs.writeText "guest-vm.nft" ''
    table inet guest_vm {}
    delete table inet guest_vm
    table inet guest_vm {
      set blocked {
        type ipv4_addr
        flags interval
        elements = { ${lib.concatStringsSep ", " cfg.blockedPrefixes} }
      }
      chain input {
        type filter hook input priority filter - 10; policy accept;
        iifname "${tap}" ct state established,related accept
        iifname "${tap}" udp dport 67 accept
        iifname "${tap}" drop
      }
      chain forward {
        type filter hook forward priority filter - 10; policy accept;
        iifname "${tap}" meta nfproto ipv6 drop
        iifname "${tap}" ip daddr @blocked drop
        oifname "${tap}" ct state established,related accept
        oifname "${tap}" ip saddr @blocked drop
        oifname "${tap}" ip daddr ${guestAddress} tcp dport 22 accept
        oifname "${tap}" drop
      }
    }
    table ip guest_vm_nat {}
    delete table ip guest_vm_nat
    table ip guest_vm_nat {
      chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        iifname != "${tap}" fib daddr type local tcp dport ${toString cfg.sshPort} dnat to ${guestAddress}:22
      }
      chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip saddr ${subnet} oifname != "${tap}" masquerade
      }
    }
  '';
in
{
  options.services.guest-vm = {
    enable = lib.mkEnableOption "one disk-booted QEMU/KVM guest whose system its owner installs over SSH";

    name = lib.mkOption {
      type = lib.types.strMatching "[a-z0-9-]+";
      description = "Name of the guest: its state directory under /var/lib/guest-vm and the installer's host name.";
    };

    cpus = lib.mkOption {
      type = lib.types.ints.positive;
      description = "Guest vCPUs (host threads, not pinned).";
    };

    memoryMib = lib.mkOption {
      type = lib.types.ints.positive;
      description = "Guest memory in MiB. Not preallocated: the host commits pages as the guest touches them.";
    };

    diskSizeGib = lib.mkOption {
      type = lib.types.ints.positive;
      description = "Size of the guest's disk, a sparse raw file. Raising it grows the file at the next start; lowering it does nothing.";
    };

    sshPort = lib.mkOption {
      type = lib.types.port;
      description = "TCP port of the host forwarded to the guest's port 22.";
    };

    authorizedKeys = lib.mkOption {
      type = lib.types.nonEmptyListOf lib.types.str;
      description = "SSH keys of root in the installer. The installed system has its own.";
    };

    nameservers = lib.mkOption {
      type = lib.types.nonEmptyListOf lib.types.str;
      default = [
        "1.1.1.1"
        "9.9.9.9"
      ];
      description = "Resolvers handed to the guest by DHCP; the host runs none for it.";
    };

    blockedPrefixes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "10.0.0.0/8"
        "172.16.0.0/12"
        "192.168.0.0/16"
        "100.64.0.0/10"
        "169.254.0.0/16"
      ];
      description = "IPv4 prefixes the guest may not reach through the host.";
    };

    cpuWeight = lib.mkOption {
      type = lib.types.ints.between 1 10000;
      default = 50;
      description = "systemd CPUWeight of the guest. Below the default 100, so CI jobs win when the host is saturated.";
    };

    installerModules = lib.mkOption {
      type = lib.types.listOf lib.types.deferredModule;
      default = [ ];
      description = "Extra NixOS modules for the installer.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !config.networking.nftables.enable;
        message = "services.guest-vm loads its own nftables tables beside an iptables firewall; with networking.nftables.enable they would be flushed.";
      }
    ];

    # Nested virtualisation: the guest runs VMs of its own.
    boot.extraModprobeConfig = ''
      options kvm_amd nested=1
      options kvm_intel nested=1
    '';
    boot.kernelModules = [ "vhost_net" ];
    boot.kernel.sysctl."net.ipv4.ip_forward" = 1;

    users.users.${user} = {
      isSystemUser = true;
      group = user;
      extraGroups = [ "kvm" ];
    };
    users.groups.${user} = { };

    networking.interfaces.${tap} = {
      virtual = true;
      virtualType = "tap";
      virtualOwner = user;
      ipv4.addresses = [
        {
          address = hostAddress;
          inherit prefixLength;
        }
      ];
    };
    networking.dhcpcd.denyInterfaces = [ tap ];
    # An accept in our own table is not final; the host firewall must agree.
    networking.firewall.interfaces.${tap}.allowedUDPPorts = [ 67 ];

    systemd.services.guest-vm-nftables = {
      description = "nftables rules for the guest VM";
      wantedBy = [ "multi-user.target" ];
      before = [ "guest-vm.service" ];
      after = [ "firewall.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${lib.getExe pkgs.nftables} -f ${ruleset}";
        ExecStop = "${pkgs.bash}/bin/bash -c '${lib.getExe pkgs.nftables} delete table inet guest_vm; ${lib.getExe pkgs.nftables} delete table ip guest_vm_nat'";
      };
    };

    # DHCP only (`--port=0`): one fixed lease for the guest.
    systemd.services.guest-vm-dhcp = {
      description = "DHCP for the guest VM";
      wantedBy = [ "multi-user.target" ];
      requires = [ "sys-subsystem-net-devices-${tap}.device" ];
      after = [ "sys-subsystem-net-devices-${tap}.device" ];
      serviceConfig = {
        RuntimeDirectory = "guest-vm-dhcp";
        ExecStart = lib.concatStringsSep " " [
          (lib.getExe' pkgs.dnsmasq "dnsmasq")
          "--keep-in-foreground"
          "--conf-file=/dev/null"
          "--no-hosts"
          "--port=0"
          "--interface=${tap}"
          "--bind-dynamic"
          "--dhcp-authoritative"
          "--dhcp-range=${guestAddress},${guestAddress},255.255.255.252,12h"
          "--dhcp-host=${mac},${guestAddress}"
          "--dhcp-option=option:router,${hostAddress}"
          "--dhcp-option=option:dns-server,${lib.concatStringsSep "," cfg.nameservers}"
          "--dhcp-leasefile=/run/guest-vm-dhcp/leases"
          "--pid-file="
          "--user=nobody"
          "--group=nogroup"
        ];
        Restart = "always";
        RestartSec = 5;
      };
    };

    systemd.services.guest-vm = {
      description = "guest VM ${cfg.name}";
      wantedBy = [ "multi-user.target" ];
      requires = [
        "sys-subsystem-net-devices-${tap}.device"
        "guest-vm-nftables.service"
      ];
      after = [
        "sys-subsystem-net-devices-${tap}.device"
        "guest-vm-nftables.service"
      ];
      # A deploy must not reboot the guest under its owner; a changed
      # definition applies at the guest's next boot.
      restartIfChanged = false;
      stopIfChanged = false;
      serviceConfig = {
        Type = "exec";
        User = user;
        Group = user;
        SupplementaryGroups = [ "kvm" ];
        ExecStart = start;
        ExecStop = stop;
        TimeoutStopSec = "150s";
        # Also after a clean exit: that is the guest rebooting.
        Restart = "always";
        RestartSec = 2;
        StateDirectory = "guest-vm/${cfg.name}";
        StateDirectoryMode = "0700";
        RuntimeDirectory = "guest-vm";
        RuntimeDirectoryMode = "0700";
        CPUWeight = cfg.cpuWeight;
        # The host has no swap and qemu is its largest process. Killing it
        # costs the guest its unwritten data, killing a CI job costs a retry.
        OOMScoreAdjust = -500;
        LimitNOFILE = 65536;
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        LockPersonality = true;
      };
    };
  };
}
