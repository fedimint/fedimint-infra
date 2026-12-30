{
  system,
  nixpkgs,
  agenix,
  module,
  tauPackage,
  isolatePackage,
  ghBrokerPackage,
  githubNotificationsPackage,
  skillsSource,
}:

let
  lib = nixpkgs.lib;
  pkgs = nixpkgs.legacyPackages.${system};
  dummyPackage =
    name:
    pkgs.writeShellScriptBin name ''
      echo "test-only package" >&2
      exit 1
    '';
  dummyIsolatePackage = pkgs.writeShellScriptBin "isolate" ''
    if [ -n "''${TAU_FEDIMINT_TEST_CAPTURE-}" ]; then
      {
        printf '%s\0' "$PWD"
        printf '%s\0' "$HOME"
        printf '%s\0' "$XDG_CONFIG_HOME"
        printf '%s\0' "$XDG_STATE_HOME"
        printf '%s\0' "$XDG_CACHE_HOME"
        printf '%s\0' "$XDG_RUNTIME_DIR"
        printf '%s\0' "$@"
      } >"$TAU_FEDIMINT_TEST_CAPTURE"
      exit 0
    fi
    echo "test-only isolate" >&2
    exit 42
  '';
  actionToken = builtins.toFile "action-token.age" "test-only";
  sshKey = builtins.toFile "ssh-private-key.age" "test-only";
  disabled = nixpkgs.lib.nixosSystem {
    inherit system;
    modules = [
      agenix.nixosModules.default
      module
      {
        system.stateVersion = "26.05";
        services.tau-fedimint-bot = {
          enable = true;
          inherit
            tauPackage
            ghBrokerPackage
            skillsSource
            ;
          isolatePackage = dummyIsolatePackage;
          clankPackage = dummyPackage "clank";
          githubTokenAgeFile = actionToken;
          sshPrivateKeyAgeFile = sshKey;
          sshAuthorizedKeys = [ "ssh-ed25519 test-only" ];
        };
      }
    ];
  };
  weeklyCheck =
    pkgs.runCommand "tau-weekly-summary-check"
      {
        nativeBuildInputs = [ pkgs.python3 ];
      }
      ''
        export PYTHONTZPATH=${pkgs.tzdata}/share/zoneinfo
        python3 ${./tau-weekly-summary.py} ${../.agents/skills/fedimint-bot-weekly-dev-summary/tau-weekly-summary.py}
        python3 ${./tau-github-collect.py} ${../.agents/skills/fedimint-bot-github-cli/tau-github-collect.py}
        mkdir "$out"
      '';
  disabledStart = disabled.config.systemd.services.tau-fedimint-bot.serviceConfig.ExecStart;
  alertsEnabled = disabled.extendModules {
    modules = [
      {
        services.tau-fedimint-bot.discord = {
          enable = true;
          package = dummyPackage "tau-ext-discord";
          guildId = 10;
          channelId = 20;
          allowedUserIds = [ 30 ];
          alerts = {
            channelId = 40;
            webhookId = 50;
          };
          tokenAgeFile = builtins.toFile "discord-token.age" "test-only";
          identityKeyAgeFile = builtins.toFile "discord-identity.age" "test-only";
        };
      }
    ];
  };
  backportEvidencePackage =
    lib.findFirst (package: lib.getName package == "tau-backport-evidence")
      (throw "tau-backport-evidence missing with alerts configured")
      alertsEnabled.config.environment.systemPackages;
  backportEvidenceCheck =
    pkgs.runCommand "tau-backport-evidence-check"
      {
        nativeBuildInputs = [
          pkgs.gnugrep
          pkgs.jq
          pkgs.python3
        ];
      }
      ''
        harness=$(grep -Eo '/nix/store/[^ ]+-tau-fedimint-harness.yaml' \
          ${alertsEnabled.config.systemd.services.tau-fedimint-bot.serviceConfig.ExecStart})
        jq -e '.. | objects | select(.alias? == "alerts") |
           .receive == "alerts_only" and .alert_webhook_ids == [50]' "$harness"
        grep -F 'route Fedimint backport' "$harness"
        python3 ${./tau-backport-evidence.py} \
          ${backportEvidencePackage}/bin/tau-backport-evidence
        touch "$out"
      '';
  notificationsEnabled = disabled.extendModules {
    modules = [
      {
        services.tau-fedimint-bot.dailyPrGrooming.enable = true;
        services.tau-fedimint-bot.githubNotifications = {
          enable = true;
          package = githubNotificationsPackage;
          tokenAgeFile = builtins.toFile "notification-token.age" "test-only";
          identityKeyAgeFile = builtins.toFile "notification-identity.age" "test-only";
        };
      }
    ];
  };
  notificationsStart =
    notificationsEnabled.config.systemd.services.tau-fedimint-bot.serviceConfig.ExecStart;
  dailyPrStart =
    notificationsEnabled.config.systemd.user.services.tau-fedimint-daily-pr-grooming.serviceConfig.ExecStart;
  notifierStartupCheck =
    pkgs.runCommand "tau-github-startup-check"
      {
        nativeBuildInputs = [
          pkgs.gnugrep
          (pkgs.python3.withPackages (python: [ python.cbor2 ]))
        ];
      }
      ''
        harness=$(grep -Eo '/nix/store/[^ ]+-tau-fedimint-harness.yaml' ${notificationsStart})
        python3 ${./tau-github-inbox.py} ${../.agents/skills/fedimint-bot-github-cli/tau-github-inbox.py}
        python3 ${./tau-github-startup.py} \
          ${githubNotificationsPackage}/bin/tau-ext-github-standalone "$harness"
        touch "$out"
      '';
  githubRequesterPackage = lib.findFirst (
    package: lib.getName package == "fedimint-github-requester"
  ) (throw "fedimint-github-requester package missing") disabled.config.environment.systemPackages;
  patchedDirenvPackage = lib.findFirst (
    package: lib.getName package == "direnv-dpc"
  ) (throw "direnv-dpc package missing") disabled.config.environment.systemPackages;
  tauSandboxPackage =
    lib.findFirst (package: lib.getName package == "tau-fedimint-sandbox")
      (throw "tau-fedimint-sandbox package missing from the Tau bot user profile")
      disabled.config.users.users.tau-fedimint.packages;
  configCheck =
    pkgs.runCommand "tau-fedimint-bot-config-check"
      {
        nativeBuildInputs = [
          pkgs.coreutils
          pkgs.git
          pkgs.gnugrep
          pkgs.jq
          patchedDirenvPackage
        ];
      }
      ''
        set -euo pipefail

        # Check the installed host handler, not a separately assembled broker command.
        isolate_config=$(
          grep -Eo '/nix/store/[^ ]+-tau-fedimint-isolate.yaml' ${disabledStart}
        )
        jq -er '.profiles["fedimint-bot"].exec_priv.allow[]
          | select(.name == "gh-host") | .handler.script' "$isolate_config" > handler
        grep -F -- '--merge-credential fedimint' handler
        grep -F -- '--workflow-run-approval-credential fedimint' handler
        grep -F -- '--team-read-org fedimint=fedimint' handler
        grep -F -- '--public-gist-account fedimint=332691140' handler
        grep -F -- '--dismiss-own-review fedimint=332691140@fedimint/fedimint-observer \' handler

        # Both public command names must select the same patched executable.
        test "$(command -v direnv)" -ef "$(command -v direnv-dpc)"
        direnv version
        direnv-dpc version

        harness=$(grep -Eo '/nix/store/[^ ]+-tau-fedimint-harness.yaml' ${disabledStart})
        jq -e '
          (.timers == null)
          and (.profiles["fedimint-coordinator"].timers == {
            "clank-grooming": {
              daily_time: "09:30",
              utc: true,
              fire_if_missed: false,
              message: "Run the clank-grooming skill once."
            }
           })
           and (.agents.role_groups.coordinator.roles.coordinator.main_priority == 10)
           and ((.profiles["fedimint-coordinator"].tool_policy.canonical_main_only // [])
             | index("github_next_diagnostic") == null and index("github_next_triage") == null)
           and ([.agents.role_groups[].roles | to_entries[]
             | select((.value.enable_tools // [])
               | index("github_mark_read") or index("github_next_diagnostic") or index("github_next_triage"))] == [])
        ' "$harness"

        # The daily unit submits one dated task to the existing coordinator.
        # Compare its scope with the notifier's actual rendered configuration.
        harness=$(grep -Eo '/nix/store/[^ ]+-tau-fedimint-harness.yaml' ${notificationsStart})
        jq -e '
          [.agents.role_groups[].roles | to_entries[]
            | select((.value.enable_tools // []) | index("github_mark_read"))
            | .key] == ["coordinator"]
        ' "$harness"
        repos=$(jq -er '.extensions["github-notifications"].config.repositories | join(" ")' "$harness")
        sed "s|${tauPackage}/bin/tau|$PWD/tau-stub|g" ${dailyPrStart} > daily
        cat > tau-stub <<'SH'
        #!${pkgs.runtimeShell}
        set -eu
        test "$*" = 'message &tau-fedimint-bot'
        cat >> admitted
        SH
        chmod +x tau-stub
        : > admitted
        before=$(date -u +%F)
        ${pkgs.runtimeShell} daily
        after=$(date -u +%F)
        for day in "$before" "$after"; do
          printf 'Run daily-pr-grooming for UTC occurrence %s: %s\n' "$day" "$repos" > expected
          cmp -s expected admitted && break
        done
        cmp expected admitted

        configure_git_push=$(
          grep -Eo '/nix/store/[^ ]+-tau-fedimint-configure-git-push' ${disabledStart} |
            sort -u
        )
        test -n "$configure_git_push"
        for suffix in "" ".git"; do
          checkout="$TMPDIR/fedimint''${suffix//./-}"
          ${pkgs.git}/bin/git init -q "$checkout"
          ${pkgs.git}/bin/git -C "$checkout" remote add origin \
            "https://github.com/fedimint/fedimint$suffix"
          "$configure_git_push" \
            "$checkout" \
            https://github.com/fedimint/fedimint \
            git@github.com:fedimint/fedimint.git
          test "$(${pkgs.git}/bin/git -C "$checkout" remote get-url origin)" = \
            "https://github.com/fedimint/fedimint$suffix"
          test "$(${pkgs.git}/bin/git -C "$checkout" remote get-url --push origin)" = \
            "git@github.com:fedimint/fedimint.git"
          test "$(${pkgs.git}/bin/git -C "$checkout" config --local --get core.sshCommand)" = \
            "${pkgs.openssh}/bin/ssh -F /home/tau-fedimint/.ssh/config"
          ${pkgs.git}/bin/git -C "$checkout" \
            -c user.name=test -c user.email=test@example.com \
            commit --allow-empty -qm initial
          worktree="$checkout-worktree"
          ${pkgs.git}/bin/git -C "$checkout" worktree add -q "$worktree"
          test "$(${pkgs.git}/bin/git -C "$worktree" config --local --get core.sshCommand)" = \
            "${pkgs.openssh}/bin/ssh -F /home/tau-fedimint/.ssh/config"
          "$configure_git_push" \
            "$checkout" \
            https://github.com/fedimint/fedimint \
            git@github.com:fedimint/fedimint.git
        done
        unexpected="$TMPDIR/unexpected"
        ${pkgs.git}/bin/git init -q "$unexpected"
        ${pkgs.git}/bin/git -C "$unexpected" remote add origin \
          https://github.com/fedimint/fedimint-infra
        ! "$configure_git_push" \
          "$unexpected" \
          https://github.com/fedimint/fedimint \
          git@github.com:fedimint/fedimint.git
        test "$(${pkgs.git}/bin/git -C "$unexpected" remote get-url --push origin)" = \
          "https://github.com/fedimint/fedimint-infra"
        ssh_origin="$TMPDIR/ssh-origin"
        ${pkgs.git}/bin/git init -q "$ssh_origin"
        ${pkgs.git}/bin/git -C "$ssh_origin" remote add origin \
          git@github.com:fedimint/fedimint.git
        ! "$configure_git_push" \
          "$ssh_origin" \
          https://github.com/fedimint/fedimint \
          git@github.com:fedimint/fedimint.git
        ambiguous="$TMPDIR/ambiguous"
        ${pkgs.git}/bin/git init -q "$ambiguous"
        ${pkgs.git}/bin/git -C "$ambiguous" remote add origin \
          https://github.com/fedimint/fedimint
        ${pkgs.git}/bin/git -C "$ambiguous" config --add remote.origin.pushurl \
          git@github.com:fedimint/fedimint.git
        ${pkgs.git}/bin/git -C "$ambiguous" config --add remote.origin.pushurl \
          git@github.com:fedimint/other.git
        ! "$configure_git_push" \
          "$ambiguous" \
          https://github.com/fedimint/fedimint \
          git@github.com:fedimint/fedimint.git
        unexpected_push="$TMPDIR/unexpected-push"
        ${pkgs.git}/bin/git init -q "$unexpected_push"
        ${pkgs.git}/bin/git -C "$unexpected_push" remote add origin \
          https://github.com/fedimint/fedimint
        ${pkgs.git}/bin/git -C "$unexpected_push" remote set-url --push origin \
          git@github.com:fedimint/other.git
        ! "$configure_git_push" \
          "$unexpected_push" \
          https://github.com/fedimint/fedimint \
          git@github.com:fedimint/fedimint.git
        rewritten="$TMPDIR/rewritten"
        ${pkgs.git}/bin/git init -q "$rewritten"
        ${pkgs.git}/bin/git -C "$rewritten" remote add origin \
          https://github.com/fedimint/fedimint
        ${pkgs.git}/bin/git -C "$rewritten" config \
          'url.ssh://git@other.example/.insteadOf' git@github.com:
        ! "$configure_git_push" \
          "$rewritten" \
          https://github.com/fedimint/fedimint \
          git@github.com:fedimint/fedimint.git
        test "$(${pkgs.git}/bin/git -C "$rewritten" remote get-url --push origin)" = \
          "https://github.com/fedimint/fedimint"

        touch "$out"
      '';
  githubRequesterCheck =
    pkgs.runCommand "tau-fedimint-github-requester-check"
      {
        nativeBuildInputs = [ pkgs.coreutils ];
      }
      ''
        set -euo pipefail
        mkdir -p "$TMPDIR/bin"
        cat >"$TMPDIR/bin/gh" <<'EOF'
        #!${pkgs.runtimeShell}
        set -eu
        [ "$1" = api ] || exit 97
        case "$2" in
          repos/fedimint/fedimint/contributors)
            [ "$3" = --paginate ] && [ "$4" = --slurp ] || exit 96
            case "''${mode:-}" in
              failed) exit 1 ;;
              malformed) printf '%s\n' '[[{"login":"read-user"}],[{"login":null}]]' ;;
              *) printf '%s\n' '[[{"login":"first-page"}],[{"login":"read-user"},{"login":"dependabot[bot]"}]]' ;;
            esac
            ;;
          *)
            exit 95
            ;;
        esac
        EOF
        chmod +x "$TMPDIR/bin/gh"
        export PATH="$TMPDIR/bin:$PATH"
        requester=${githubRequesterPackage}/bin/fedimint-github-requester

        expect_status() {
          expected=$1
          shift
          set +e
          "$requester" "$@"
          actual=$?
          set -e
          [ "$actual" -eq "$expected" ] || {
            echo "expected status $expected, got $actual: $*" >&2
            exit 1
          }
        }

        expect_status 0 check READ-user contributor
        mode=failed expect_status 2 check read-user contributor
        mode=malformed expect_status 2 check read-user contributor
        expect_status 1 check missing-user contributor
        expect_status 64 check visible-user maintainer
        touch "$out"
      '';
  tmpfilesCheck = pkgs.testers.runNixOSTest {
    name = "tau-fedimint-bot-tmpfiles";
    nodes.machine = {
      system.stateVersion = "26.05";
      virtualisation.memorySize = 4096;
      services.resolved.enable = true;
      services.resolved.settings = disabled.config.services.resolved.settings;
      environment.etc."netns/tau-fedimint/resolv.conf".text =
        disabled.config.environment.etc."netns/tau-fedimint/resolv.conf".text;
      systemd.services.tau-fedimint-network = {
        inherit (disabled.config.systemd.services.tau-fedimint-network)
          description
          wantedBy
          before
          after
          script
          ;
        serviceConfig = {
          inherit (disabled.config.systemd.services.tau-fedimint-network.serviceConfig)
            Type
            RemainAfterExit
            ExecStopPost
            ;
        };
      };
      networking.firewall = {
        inherit (disabled.config.networking.firewall) extraCommands extraStopCommands interfaces;
      };
      boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
      users.groups.tau-fedimint.gid = 991;
      users.users.tau-fedimint = {
        isNormalUser = true;
        uid = 1001;
        group = "tau-fedimint";
        home = "/home/tau-fedimint";
        createHome = true;
        packages = disabled.config.users.users.tau-fedimint.packages;
      };
      systemd.tmpfiles.rules = disabled.config.systemd.tmpfiles.rules;
      environment.systemPackages = [
        (lib.findFirst (
          p: (p.name or "") == "agent-browser"
        ) (throw "missing agent-browser") disabled.config.environment.systemPackages)
        (lib.findFirst (
          p: lib.getName p == "tau-github-inbox"
        ) (throw "missing tau-github-inbox") disabled.config.environment.systemPackages)
        isolatePackage
        patchedDirenvPackage
        pkgs.bubblewrap
        pkgs.git
        pkgs.jq
        pkgs.iproute2
        (pkgs.python3.withPackages (python: [
          python.pillow
        ]))
      ];
    };
    testScript = ''
      import shlex

      start_all()

      machine.succeed(
          "rm -rf "
          "/tmp/public "
          "/tmp/public-target "
          "/home/tau-fedimint/.config/isolate "
          "/home/tau-fedimint/.config/agents "
          "/home/tau-fedimint/.config/tau "
          "/home/tau-fedimint/.ssh "
          "/home/tau-fedimint/.local/state/tau "
          "/home/tau-fedimint/.local/state/clank "
          "/home/tau-fedimint/.local/share/direnv "
          "/home/tau-fedimint/.cache/tau"
      )
      machine.succeed("install -d -m 0755 /home/tau-fedimint/.ssh")
      machine.succeed(
          "chown root:root "
          "/home/tau-fedimint/.config "
          "/home/tau-fedimint/.ssh "
          "/home/tau-fedimint/.local "
          "/home/tau-fedimint/.local/share "
          "/home/tau-fedimint/.local/state "
          "/home/tau-fedimint/.cache"
      )
      machine.succeed(
          "chmod 0755 "
          "/home/tau-fedimint/.config "
          "/home/tau-fedimint/.ssh "
          "/home/tau-fedimint/.local "
          "/home/tau-fedimint/.local/share "
          "/home/tau-fedimint/.local/state "
          "/home/tau-fedimint/.cache"
      )

      machine.succeed(
          "install -d -m 0700 /tmp/public-target && "
          "ln -s /tmp/public-target /tmp/public"
      )
      machine.succeed("systemd-tmpfiles --create")
      # Simulate upgrading a host with old global project and renamed bot links.
      project_skills = [
          "self-pr-grooming",
          "multipart-review",
          "fedimint-codebase",
          "fedimint-coding-style",
          "fedimint-development",
          "pr-submissions-checklist",
          "fedimint-maintainer-requests",
          "fedimint-pull-request-review",
          "fedimint-dependabot",
          "fedimint-weekly-dev-summary",
      ]
      skills_dir = "/home/tau-fedimint/.config/agents/skills"
      for name in project_skills:
          machine.fail(f"test -e {skills_dir}/{name} || test -L {skills_dir}/{name}")
      for name in [
          "daily-pr-grooming",
          "multipart-review-common",
          "multipart-review-javascript-typescript-style",
          "clank-grooming",
          "maintainers-contact-information",
          "fedimint-bot-pr-branch-rewrite",
          "fedimint-bot-maintainer-requests",
          "fedimint-bot-pull-request-review",
          "fedimint-bot-dependabot",
          "fedimint-bot-weekly-dev-summary",
      ]:
          machine.succeed(
              f"test -L {skills_dir}/{name} && "
              f"grep -Fx 'name: {name}' {skills_dir}/{name}/SKILL.md"
          )
      machine.succeed("mkdir -p /tmp/project-skill && touch /tmp/project-skill/SKILL.md")
      for name in project_skills:
          machine.succeed(f"ln -s /tmp/project-skill {skills_dir}/{name}")
      machine.succeed(f"ln -s /tmp/project-skill {skills_dir}/unrelated-skill")
      machine.succeed("systemd-tmpfiles --remove --create")
      for name in project_skills:
          machine.fail(f"test -e {skills_dir}/{name} || test -L {skills_dir}/{name}")
      machine.succeed(
          f"test -f /tmp/project-skill/SKILL.md && "
          f"test -L {skills_dir}/unrelated-skill && "
          f"test -f {skills_dir}/fedimint-bot-github-cli/SKILL.md && "
          f"test -f {skills_dir}/multipart-review-common/SKILL.md"
      )
      machine.succeed(
          "test -L /tmp/public && "
          "test \"$(stat -Lc '%u:%g:%a' /tmp/public-target)\" = 0:0:700"
      )
      machine.succeed(
          "rm /tmp/public && systemd-tmpfiles --create && "
          "test \"$(stat -c '%u:%g:%a' /tmp/public)\" = 65534:65534:1733"
      )
      machine.fail("runuser -u tau-fedimint -- ls /tmp/public")
      machine.succeed(
          "runuser -u tau-fedimint -- sh -euc '"
          "artifact=$(mktemp /tmp/public/host-artifact-XXXXXX); "
          "printf shared >\"$artifact\"; "
          "test \"$(cat \"$artifact\")\" = shared; "
          "rm \"$artifact\"'"
      )

      machine.succeed(
          "install -d -m 0700 -o tau-fedimint -g tau-fedimint "
          "/home/tau-fedimint/fedimint/fedimint "
          "/home/tau-fedimint/fedimint/fedimint-sdk "
          "/home/tau-fedimint/fedimint/fedimint-infra\n"
          "runuser -u tau-fedimint -- git -C "
          "/home/tau-fedimint/fedimint/fedimint-infra init -q\n"
          "runuser -u tau-fedimint -- git -C "
          "/home/tau-fedimint/fedimint/fedimint-infra remote add origin "
          "https://github.com/fedimint/fedimint-infra.git\n"
          "runuser -u tau-fedimint -- sh -c "
          "'printf preserve > /home/tau-fedimint/fedimint/fedimint-infra/unfinished'\n"
          "runuser -u tau-fedimint -- git -C "
          "/home/tau-fedimint/fedimint/fedimint init -q\n"
          "runuser -u tau-fedimint -- git -C "
          "/home/tau-fedimint/fedimint/fedimint remote add origin "
          "https://github.com/fedimint/fedimint.git\n"
          "runuser -u tau-fedimint -- git -C "
          "/home/tau-fedimint/fedimint/fedimint-sdk init -q\n"
          "runuser -u tau-fedimint -- git -C "
          "/home/tau-fedimint/fedimint/fedimint-sdk remote add origin "
          "https://github.com/fedimint/fedimint-sdk.git"
      )
      # Exercise the actual startup script against the production container plus
      # nested repository topology. The dummy isolate captures the daemon
      # arguments without starting Tau or firing the configured timer.
      machine.succeed(
          "runuser -u tau-fedimint -- mkdir -p -m 0700 "
          "/home/tau-fedimint/.local/state/tau/sessions/tau-fedimint-bot\n"
          "runuser -u tau-fedimint -- "
          "touch /home/tau-fedimint/.local/state/tau/sessions/tau-fedimint-bot/keep"
      )
      for _ in range(2):
          machine.succeed(
              "runuser -u tau-fedimint -- env HOME=/home/tau-fedimint "
              "TAU_FEDIMINT_TEST_CAPTURE=/home/tau-fedimint/start.argv "
              "${disabledStart}"
          )
      machine.succeed(
          "test -f /home/tau-fedimint/.local/state/tau/sessions/tau-fedimint-bot/keep\n"
          "tr '\\000' '\\n' </home/tau-fedimint/start.argv | tail -11 > /tmp/tau-serve-args\n"
          "bootstrap=$(tail -1 /tmp/tau-serve-args)\n"
          "grep -F 'Recover work that may have been in progress' \"$bootstrap\"\n"
          "printf '%s\\n' --profile fedimint-coordinator serve --session tau-fedimint-bot "
          "--create-or-existing --reset-incompatible-session "
          "--bootstrap-id fedimint-startup-recovery --bootstrap-prompt-file \"$bootstrap\" "
          "| cmp - /tmp/tau-serve-args\n"
          "test \"$(cat /home/tau-fedimint/fedimint/fedimint-infra/unfinished)\" = preserve\n"
          "test \"$(runuser -u tau-fedimint -- git -C "
          "/home/tau-fedimint/fedimint/fedimint-infra remote get-url origin)\" = "
          "https://github.com/fedimint/fedimint-infra.git\n"
          "test \"$(runuser -u tau-fedimint -- git -C "
          "/home/tau-fedimint/fedimint/fedimint-infra remote get-url --push origin)\" = "
          "git@github.com:fedimint/fedimint-infra.git"
      )
      # Use the real supervised shell, not just the outer isolate: hidden Tau
      # state must remain hidden while private grooming bookkeeping is writable.
      # The shell fixture has no provider credentials, so leave it mainless.
      bot_env = (
          "env HOME=/home/tau-fedimint "
          "PATH=/run/current-system/sw/bin:/etc/profiles/per-user/tau-fedimint/bin "
          "XDG_CONFIG_HOME=/home/tau-fedimint/.config "
          "XDG_STATE_HOME=/home/tau-fedimint/.local/state "
          "XDG_RUNTIME_DIR=/run/user/1001 "
      )
      tau = "runuser -u tau-fedimint -- " + bot_env + "${tauPackage}/bin/tau "
      state = "/home/tau-fedimint/.local/state/tau"
      machine.succeed(
          "install -d -m 0700 -o tau-fedimint -g tau-fedimint "
          "/run/user/1001\n"
          "runuser -u tau-fedimint -- mkdir -p " + state + "/ext/std-utils\n"
          "systemd-run --unit=tau-grooming-shell-test --uid=tau-fedimint "
          "--property=WorkingDirectory=/home/tau-fedimint/fedimint "
          + bot_env + "${tauPackage}/bin/tau "
          "--harness-config=agents.role_groups.coordinator.roles.coordinator.main_priority=null serve "
          "--session grooming-shell-test --create --mirror-extension-stderr"
      )
      try:
          machine.wait_until_succeeds(
              tau + "session list --json | grep -q grooming-shell-test", timeout=30
          )
      except Exception:
          print(machine.succeed("journalctl -u tau-grooming-shell-test --no-pager"))
          raise
      machine.succeed(
          tau + "dev send grooming-shell-test "
          + shlex.quote(
              "!core-shell set -eu; umask 077; "
              f"test ! -e {state}/ext/std-utils; "
              f"if mkdir {state}/papercut-grooming 2>/dev/null; then exit 1; fi; "
              f"mkdir -p {state}/ext/core-shell/papercut-grooming; "
              f"private_dir=$(mktemp -d {state}/ext/core-shell/papercut-grooming/sweep.XXXXXXXX); "
              'printf complete >"$private_dir/snapshot.md"; '
              'test "$(cat "$private_dir/snapshot.md")" = complete; '
              'test "$(stat -c %a "$private_dir")" = 700; '
              'test "$(stat -c %a "$private_dir/snapshot.md")" = 600; '
              f"printf passed >{state}/ext/core-shell/grooming-shell-check"
          )
      )
      # A successful dev send is only delivery acceptance; await the shell's
      # completed checks rather than treating that acknowledgement as success.
      machine.wait_until_succeeds(
          f"test \"$(cat {state}/ext/core-shell/grooming-shell-check)\" = passed"
      )
      machine.succeed("systemctl stop tau-grooming-shell-test")
      machine.fail("${tauSandboxPackage}/bin/tau-fedimint-sandbox --version")
      machine.wait_for_unit("tau-fedimint-network.service")
      machine.fail("runuser -u tau-fedimint -- ${tauSandboxPackage}/bin/tau-fedimint-sandbox --version")
      machine.succeed(
          "set -eu\n"
          "capture=/tmp/tau-sandbox-args\n"
          "expected=/tmp/tau-sandbox-expected\n"
          "ip netns exec tau-fedimint runuser -u tau-fedimint -- env "
          "HOME=/tmp/wrong-home "
          "XDG_CONFIG_HOME=/tmp/wrong-config "
          "XDG_STATE_HOME=/tmp/wrong-state "
          "XDG_CACHE_HOME=/tmp/wrong-cache "
          "XDG_RUNTIME_DIR=/tmp/wrong-runtime "
          "TAU_FEDIMINT_TEST_CAPTURE=\"$capture\" "
          "${tauSandboxPackage}/bin/tau-fedimint-sandbox "
          "--role 'coordinator role' \"\" '*' >/dev/null\n"
          "printf '%s\\0' "
          "'/home/tau-fedimint/fedimint' "
          "'/home/tau-fedimint' "
          "'/home/tau-fedimint/.config' "
          "'/home/tau-fedimint/.local/state' "
          "'/home/tau-fedimint/.cache' "
          "'/run/user/1001' "
          "'exec' '--profile' 'fedimint-bot' '--' "
          "'${tauPackage}/bin/tau' "
          "'--role' 'coordinator role' \"\" '*' >\"$expected\"\n"
          "cmp \"$expected\" \"$capture\""
      )
      # Use the unmodified generated production profile, the real isolate, and
      # the bot UID. Supply only a credential-free SSH socket for its required
      # mount; browser commands never leave the sandbox.
      machine.succeed(
          "install -d -m 0700 -o tau-fedimint -g tau-fedimint /run/user/1001\n"
          "runuser -u tau-fedimint -- ${pkgs.openssh}/bin/ssh-agent "
          "-a /run/user/1001/tau-fedimint-ssh-agent.sock\n"
          "runuser -u tau-fedimint -- env HOME=/home/tau-fedimint "
          "XDG_RUNTIME_DIR=/run/user/1001 "
          "timeout -k 5 120 isolate -c /home/tau-fedimint/fedimint "
          "exec --profile fedimint-bot -- "
          "bash ${./tau-agent-browser-smoke.sh}",
          timeout=150,
      )
      # The installed inbox ledger must survive the sandbox that created it.
      machine.succeed(
          "runuser -u tau-fedimint -- env HOME=/home/tau-fedimint "
          "XDG_RUNTIME_DIR=/run/user/1001 "
          "isolate -c /home/tau-fedimint/fedimint "
          "exec --profile fedimint-bot -- tau-github-inbox pending"
      )
      machine.succeed("test -s /home/tau-fedimint/fedimint/.github-inbox.sqlite3")
      machine.succeed(
          "timeout -k 5 60 python ${./tau-scratch-cleanup.py} "
          "${pkgs.writeText "tau-scratch-tmpfiles.conf" (lib.concatStringsSep "\n" disabled.config.systemd.tmpfiles.rules)}",
          timeout=75,
      )
      # Reproduce the overflow-owner failure, then run Git's real configured
      # SSH transport in the same isolate. Port 1 is deliberately closed:
      # reaching connect(2) proves OpenSSH accepted the bot-owned -F config.
      machine.succeed(
          "cp /home/tau-fedimint/.config/isolate/isolate.yaml "
          "/home/tau-fedimint/.config/isolate/isolate.yaml.saved\n"
          "printf 'Host *\\n' "
          ">/home/tau-fedimint/fedimint/root-owned-ssh-config\n"
          "chmod 0444 /home/tau-fedimint/fedimint/root-owned-ssh-config\n"
          "printf 'Include "
          "/home/tau-fedimint/fedimint/root-owned-ssh-config\\n' "
          ">/home/tau-fedimint/fedimint/negative-ssh-config\n"
          "chown tau-fedimint:tau-fedimint "
          "/home/tau-fedimint/fedimint/negative-ssh-config\n"
          "chmod 0600 /home/tau-fedimint/fedimint/negative-ssh-config\n"
          "jq '.profiles[\"fedimint-bot\"].bind |= map(select("
          ".path == \"/home/tau-fedimint/fedimint\" or "
          ".path == \"/tmp/public\" or "
          ".path == \"/home/tau-fedimint/.gitconfig\" or "
          ".path == \"/home/tau-fedimint/.ssh/config\"))' "
          "/home/tau-fedimint/.config/isolate/isolate.yaml "
          ">/home/tau-fedimint/.config/isolate/isolate.yaml.new\n"
          "mv /home/tau-fedimint/.config/isolate/isolate.yaml.new "
          "/home/tau-fedimint/.config/isolate/isolate.yaml\n"
          "chown tau-fedimint:tau-fedimint "
          "/home/tau-fedimint/.config/isolate/isolate.yaml\n"
          "install -d -m 0700 -o tau-fedimint -g tau-fedimint "
          "/home/tau-fedimint/.runtime\n"
          "runuser -u tau-fedimint -- env HOME=/home/tau-fedimint "
          "XDG_RUNTIME_DIR=/home/tau-fedimint/.runtime "
          "isolate -c /home/tau-fedimint/fedimint "
          "exec --profile fedimint-bot -- bash -euc '"
          "cd /home/tau-fedimint/fedimint/fedimint; "
          "set +e; "
          "bad_output=$(git -c core.sshCommand=\"${pkgs.openssh}/bin/ssh "
          "-F /home/tau-fedimint/fedimint/negative-ssh-config\" "
          "ls-remote ssh://git@127.0.0.1:1/unused 2>&1); "
          "bad_status=$?; "
          "set -e; "
          "test \"$bad_status\" -ne 0; "
          "printf \"%s\\n\" \"$bad_output\" | grep -F "
          "\"Bad owner or permissions\"; "
          "git init -q /home/tau-fedimint/fedimint/new-ssh-checkout; "
          "for directory in /home/tau-fedimint/fedimint "
          "/home/tau-fedimint/fedimint/new-ssh-checkout; do "
          "cd \"$directory\"; "
          "set +e; "
          "output=$(GIT_TRACE=1 git ls-remote ssh://git@127.0.0.1:1/unused 2>&1); "
          "status=$?; "
          "set -e; "
          "test \"$status\" -ne 0; "
          "printf \"%s\\n\" \"$output\" | grep -F "
          "\"${pkgs.openssh}/bin/ssh -F /home/tau-fedimint/.ssh/config\"; "
          "printf \"%s\\n\" \"$output\" | grep -F \"Connection refused\"; "
          "! printf \"%s\\n\" \"$output\" | grep -F \"Bad owner or permissions\"; "
          "done; "
          "rm -rf /home/tau-fedimint/fedimint/new-ssh-checkout'\n"
          "mv /home/tau-fedimint/.config/isolate/isolate.yaml.saved "
          "/home/tau-fedimint/.config/isolate/isolate.yaml\n"
          "rm /home/tau-fedimint/fedimint/root-owned-ssh-config "
          "/home/tau-fedimint/fedimint/negative-ssh-config"
      )

      # Exercise the published isolate/broker import-context protocol with the
      # generated production handler. Remove unrelated required binds so this
      # source-only VM can run without the live SSH agent.
      machine.succeed(
          "jq '"
          ".profiles[\"fedimint-bot\"].bind |= "
          "map(select(.path == \"/home/tau-fedimint/fedimint\" "
          "or .path == \"/tmp/public\"))"
          "' /home/tau-fedimint/.config/isolate/isolate.yaml "
          ">/home/tau-fedimint/.config/isolate/isolate.yaml.new\n"
          "mv /home/tau-fedimint/.config/isolate/isolate.yaml.new "
          "/home/tau-fedimint/.config/isolate/isolate.yaml\n"
          "chown tau-fedimint:tau-fedimint "
          "/home/tau-fedimint/.config/isolate/isolate.yaml\n"
          "install -d -m 0700 -o tau-fedimint -g tau-fedimint "
          "/home/tau-fedimint/.runtime "
          "/home/tau-fedimint/fedimint/fedimint/reviews/deep\n"
          "runuser -u tau-fedimint -- sh -euc '"
          "printf nested >"
          "/home/tau-fedimint/fedimint/fedimint/reviews/deep/review.md; "
          "printf shared >\"$(mktemp /tmp/public/review-import-XXXXXX)\"; "
          "printf outside >/home/tau-fedimint/outside.md; "
          "ln -s review.md "
          "/home/tau-fedimint/fedimint/fedimint/reviews/deep/linked.md; "
          "printf hardlink >"
          "/home/tau-fedimint/fedimint/fedimint/reviews/deep/hard-source.md; "
          "ln /home/tau-fedimint/fedimint/fedimint/reviews/deep/hard-source.md "
          "/home/tau-fedimint/fedimint/fedimint/reviews/deep/hardlink.md; "
          "mkfifo /home/tau-fedimint/fedimint/fedimint/reviews/deep/fifo.md'"
      )
      shared_body = machine.succeed(
          "find /tmp/public -maxdepth 1 -name 'review-import-*' -print -quit"
      ).strip()
      import_base = (
          "runuser -u tau-fedimint -- env HOME=/home/tau-fedimint "
          "XDG_RUNTIME_DIR=/home/tau-fedimint/.runtime "
          "isolate -c /home/tau-fedimint/fedimint "
          "exec --profile fedimint-bot -- ${pkgs.runtimeShell} -c '"
          "cd /home/tau-fedimint/fedimint/fedimint/reviews/deep && "
          "gh pr review 1 -R fedimint/fedimint --comment --body-file \"$1\""
          "' sh "
      )
      # Configured organization team reads reach credential loading; other
      # organizations remain denied before any credential access.
      for command, accepted in [
          ("api orgs/fedimint/teams/lightning/members --paginate", True),
          ("api orgs/fedimint/teams/lightning/memberships/dpc", True),
          ("api orgs/other-org/teams/lightning/members --paginate", False),
          ("discussion view 1 -R fedimint/fedimint", False),
          ("api graphql", False),
          ("repo fork fedimint/fedimint --clone=false --remote=false", False),
      ]:
          status, output = machine.execute(
              "runuser -u tau-fedimint -- env HOME=/home/tau-fedimint "
              "XDG_RUNTIME_DIR=/home/tau-fedimint/.runtime "
              "isolate -c /home/tau-fedimint/fedimint "
              "exec --profile fedimint-bot -- ${pkgs.runtimeShell} -c "
              "'cd /home/tau-fedimint/fedimint && "
              "gh " + command + "' 2>&1"
          )
          assert status == (125 if accepted else 126), (command, status, output)
          if accepted:
              assert "open GitHub token secret: No such file or directory" in output, output
          else:
              assert "gh invocation denied by isolate policy" in output, output
              assert "open GitHub token secret" not in output, output

      for name, body in [
          ("nested-relative", "review.md"),
          ("shared-absolute", shared_body),
      ]:
          status, output = machine.execute(import_base + body + " 2>&1")
          assert status == 125, (name, status, output)
          assert "open GitHub token secret: No such file or directory" in output
      for name, body in [
          ("outside-absolute", "/home/tau-fedimint/outside.md"),
          ("symlink", "linked.md"),
          ("hardlink", "hardlink.md"),
          ("fifo", "fifo.md"),
          ("cross-root-parent", "../../../../../../tmp/public/" + shared_body.rsplit("/", 1)[1]),
      ]:
          status, output = machine.execute(import_base + body + " 2>&1")
          assert status == 126, (name, status, output)
          assert "could not securely import text file" in output
          assert "open GitHub token secret" not in output

    '';
  };
in
pkgs.linkFarm "tau-fedimint-bot-checks" [
  {
    name = "notifier-startup";
    path = notifierStartupCheck;
  }
  {
    name = "weekly-summary";
    path = weeklyCheck;
  }
  {
    name = "backport-evidence";
    path = backportEvidenceCheck;
  }
  {
    name = "config";
    path = configCheck;
  }
  {
    name = "tmpfiles";
    path = tmpfilesCheck;
  }
  {
    name = "github-requester";
    path = githubRequesterCheck;
  }
]
