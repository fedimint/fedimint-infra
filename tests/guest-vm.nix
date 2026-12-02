# Boots the guest VM of ../modules/guest-vm.nix on a host that also runs
# Docker, as the runners do, and checks the installer boot, key-only SSH
# through the forwarded port, NAT, the drops in both directions, that the
# rules survive reloads and a Docker restart, and the disk/rescue boot choice.
# Needs nested KVM on the build machine.
{
  system,
  nixpkgs,
  module,
}:
let
  pkgs = nixpkgs.legacyPackages.${system};
  keys = import "${nixpkgs}/nixos/tests/ssh-keys.nix" pkgs;
  image = pkgs.dockerTools.buildImage {
    name = "web";
    tag = "test";
    copyToRoot = [ pkgs.busybox ];
  };
  state = "/var/lib/guest-vm/test-guest";
in
pkgs.testers.runNixOSTest {
  name = "guest-vm";

  nodes.host =
    { ... }:
    {
      imports = [ module ];
      virtualisation = {
        memorySize = 6144;
        cores = 4;
        diskSize = 8192;
        docker.enable = true;
      };
      services.openssh.enable = true;
      environment.systemPackages = [ pkgs.nftables ];
      # As on the runners (hosts/runner/configuration.nix).
      networking.dhcpcd.denyInterfaces = [
        "veth*"
        "docker*"
      ];
      services.guest-vm = {
        enable = true;
        name = "test-guest";
        cpus = 2;
        memoryMib = 3072;
        diskSizeGib = 2;
        sshPort = 2222;
        authorizedKeys = [ keys.snakeOilPublicKey ];
        # Not 192.168.0.0/16: the test network stands in for the internet.
        blockedPrefixes = [
          "10.0.0.0/8"
          "172.16.0.0/12"
          "169.254.0.0/16"
        ];
        # A second port on the guest that nothing forwards.
        installerModules = [
          {
            services.openssh.ports = [
              22
              9000
            ];
          }
        ];
      };
    };

  nodes.client =
    { ... }:
    {
      services.openssh.enable = true;
    };

  testScript =
    { nodes, ... }:
    let
      hostIp = nodes.host.networking.primaryIPAddress;
      clientIp = nodes.client.networking.primaryIPAddress;
    in
    ''
      start_all()

      for machine in [client, host]:
          machine.succeed(
              "install -m 0600 ${keys.snakeOilPrivateKey} /root/key"
          )
      ssh = (
          # -n: left with the test driver's console as its stdin, ssh now and
          # then never returns.
          "ssh -n -p 2222 -i /root/key -o StrictHostKeyChecking=no "
          "-o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 "
          "-o ServerAliveInterval=5 -o ServerAliveCountMax=3 root@${hostIp} "
      )

      def guest(command):
          return ssh + "'" + command + "'"

      def connects(address, port):
          return f"timeout 5 bash -c \"</dev/tcp/{address}/{port}\""

      def diagnose():
          print(host.execute(
              "systemctl status guest-vm --no-pager | head -15; top -b -n1 | head -12; "
              "tail -c 2000 ${state}/console.log; "
              "timeout 20 ssh -n -i /root/key -o StrictHostKeyChecking=no "
              "-o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 root@10.88.0.2 "
              "'uptime; ps aux | grep -E \"sshd|bash|timeout\"' 2>&1"
          )[1])
          print(client.execute("timeout 20 " + guest("uptime") + " 2>&1; echo again=$?")[1])

      def blocked(address, port):
          # 124 is the guest's own timeout: a silent drop, not a refusal.
          # The outer kill (137) turns a stalled session into a failure.
          status, output = client.execute(
              "timeout -s KILL 60 " + guest(connects(address, port)) + " 2>&1"
          )
          if status != 124:
              diagnose()
              raise Exception(f"guest to {address}:{port}: status {status}: {output}")

      def rule_count():
          return host.succeed("nft list ruleset | grep -c guestvm0").strip()

      host.wait_for_unit("guest-vm.service")
      host.wait_for_unit("docker.service")
      host.succeed("journalctl -u guest-vm | grep -q 'installer (blank disk)'")

      with subtest("installer: key-only SSH through the forwarded port"):
          client.wait_until_succeeds(guest("true"), timeout=600)
          assert "installer" in client.succeed(guest("hostname"))
          # Without the key the server offers nothing but publickey.
          refused = client.fail(
              "ssh -n -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "
              "-o BatchMode=yes -o PubkeyAuthentication=no root@${hostIp} true 2>&1"
          )
          assert "Permission denied (publickey)" in refused, refused
          client.succeed(guest("test -e /sys/firmware/efi"))
          client.succeed(guest("test -b /dev/vda"))

      with subtest("guest reaches the outside through NAT"):
          client.succeed(guest(connects("${clientIp}", 22)))

      host.succeed("docker load < ${image}")
      host.succeed(
          "docker run -d --name web -p 8080:8080 web:test "
          "busybox httpd -f -p 8080"
      )
      container = host.succeed(
          "docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' web"
      ).strip()
      assert container.startswith("172."), container

      def drops():
          # What the guest is denied is open to others.
          client.succeed(connects("${hostIp}", 8080))
          client.succeed(connects("${hostIp}", 22))
          host.succeed(connects("10.88.0.2", 9000))
          blocked("${hostIp}", 8080)
          blocked(container, 8080)
          blocked("10.88.0.1", 22)
          blocked("${hostIp}", 22)
          host.succeed(connects("10.88.0.2", 22))
          host.fail("docker exec web sh -c 'echo | nc -w 5 10.88.0.2 22'")
          host.fail("docker exec web sh -c 'echo | nc -w 5 ${hostIp} 2222'")
          host.fail("docker exec web sh -c 'echo | nc -w 5 10.88.0.2 9000'")

      with subtest("drops between the guest, the host and containers"):
          drops()

      with subtest("reloads leave no duplicates, a Docker restart no gap"):
          before = rule_count()
          host.succeed("systemctl restart guest-vm-nftables")
          host.succeed("systemctl restart guest-vm-nftables")
          host.succeed("systemctl reload firewall")
          assert rule_count() == before, (before, rule_count())
          host.succeed("systemctl restart docker && docker start web")
          client.wait_until_succeeds(connects("${hostIp}", 8080), timeout=60)
          assert rule_count() == before, (before, rule_count())
          drops()

      with subtest("a guest reboot comes back"):
          boot = client.succeed(guest("cat /proc/sys/kernel/random/boot_id"))
          client.succeed(guest("systemctl reboot") + " || true")
          client.wait_until_succeeds(
              guest("cat /proc/sys/kernel/random/boot_id") + " | grep -qvx " + boot.strip(),
              timeout=600,
          )

      with subtest("stop powers the guest down; a partitioned disk boots from disk"):
          host.succeed("systemctl stop guest-vm")
          host.fail("journalctl -u guest-vm | grep -q 'ignored the power button'")
          host.succeed("echo 'label: gpt' | sfdisk ${state}/disk.raw")
          host.succeed("systemctl start guest-vm")
          host.wait_until_succeeds("journalctl -u guest-vm | grep -q 'booting from disk'")

      with subtest("the rescue flag boots the installer again"):
          host.succeed("touch ${state}/rescue")
          # Nothing on the disk answers the power button; a kill is a reboot.
          host.succeed("systemctl kill --signal=KILL guest-vm")
          client.wait_until_succeeds(guest("true"), timeout=600)
          host.succeed("journalctl -u guest-vm | grep -q 'installer (rescue flag)'")
    '';
}
