{
  pkgs,
  ...
}:
let
  # Generate ed25519 key pairs at build time; the store paths are part of
  # each VM's closure so the files are accessible inside the VM.
  key1 = pkgs.runCommand "ssh-test-key-1" { } ''
    mkdir -p $out
    ${pkgs.openssh}/bin/ssh-keygen -t ed25519 -f $out/key -N "" -C "nixos-kiosk-test-1" -q
  '';
  key2 = pkgs.runCommand "ssh-test-key-2" { } ''
    mkdir -p $out
    ${pkgs.openssh}/bin/ssh-keygen -t ed25519 -f $out/key -N "" -C "nixos-kiosk-test-2" -q
  '';

  # Settings shared by all four nodes. Uses the real kiosk modules so that the
  # sshd config and the ownership of the directories holding the runtime
  # authorized keys file match production.
  common =
    { ... }:
    {
      imports = [
        ../../nix/appliance.nix
        ../../nix/wifi-setup.nix
        ../../nix/firstboot.nix
      ];

      kiosk.enable = true;
      kiosk.firstboot.enable = true;

      # mac80211_hwsim provides a virtual WiFi device for the kiosk daemon.
      boot.kernelModules = [ "mac80211_hwsim" ];

      services.openssh.settings.KbdInteractiveAuthentication = false;

      # Place both private keys under /etc so root can use them in the test
      # script.  mode 0400 satisfies ssh's strict permission check.
      environment.etc."test-key-1" = {
        source = "${key1}/key";
        mode = "0400";
      };
      environment.etc."test-key-2" = {
        source = "${key2}/key";
        mode = "0400";
      };
    };

  # Write a kiosk.conf containing key2 so kiosk-firstboot.service installs it.
  confKey = {
    boot.postBootCommands = ''
      mkdir -p /boot/firmware
      echo "ssh_authorized_key=$(cat ${key2}/key.pub)" > /boot/firmware/kiosk.conf
    '';
  };
in
pkgs.testers.runNixOSTest {
  name = "app-ssh";

  nodes = {
    # 1. No key — SSH must be rejected.
    no_key = {
      imports = [ common ];
      boot.postBootCommands = ''
        mkdir -p /boot/firmware
      '';
    };

    # 2. Key set via NixOS option (kiosk.sshAuthorizedKeys in production).
    nixos_option = {
      imports = [ common ];
      users.users.nixos.openssh.authorizedKeys.keyFiles = [ "${key1}/key.pub" ];
      boot.postBootCommands = ''
        mkdir -p /boot/firmware
      '';
    };

    # 3. Key set via firstboot kiosk.conf.
    conf_key = {
      imports = [
        common
        confKey
      ];
    };

    # 4. Both sources set — both keys must work independently.
    both_keys = {
      imports = [
        common
        confKey
      ];
      users.users.nixos.openssh.authorizedKeys.keyFiles = [ "${key1}/key.pub" ];
    };
  };

  testScript = ''
    no_key.start()
    nixos_option.start()
    conf_key.start()
    both_keys.start()

    for m in [no_key, nixos_option, conf_key, both_keys]:
        m.wait_for_unit("sshd.service")
        m.wait_for_unit("kiosk-firstboot.service")

    ssh_opts = "-n -o StrictHostKeyChecking=no -o BatchMode=yes -o ConnectTimeout=10 -p 22"

    with subtest("no_key: SSH login rejected with no authorized key configured"):
        rc, _ = no_key.execute(
            f"timeout 30 ssh {ssh_opts} -i /etc/test-key-1 nixos@localhost echo ok"
        )
        assert rc != 0, "Expected SSH to fail when no key is authorized"

    with subtest("nixos_option: NixOS option key is accepted"):
        nixos_option.succeed(
            f"timeout 30 ssh {ssh_opts} -i /etc/test-key-1 nixos@localhost echo ok"
        )

    with subtest("nixos_option: conf key is rejected (not installed)"):
        rc, _ = nixos_option.execute(
            f"timeout 30 ssh {ssh_opts} -i /etc/test-key-2 nixos@localhost echo ok"
        )
        assert rc != 0, "Expected conf key to be rejected on nixos_option node"

    with subtest("conf_key: firstboot conf key is accepted"):
        conf_key.succeed(
            f"timeout 30 ssh {ssh_opts} -i /etc/test-key-2 nixos@localhost echo ok"
        )

    with subtest("conf_key: NixOS option key is rejected (not installed)"):
        rc, _ = conf_key.execute(
            f"timeout 30 ssh {ssh_opts} -i /etc/test-key-1 nixos@localhost echo ok"
        )
        assert rc != 0, "Expected NixOS option key to be rejected on conf_key node"

    with subtest("both_keys: NixOS option key works"):
        both_keys.succeed(
            f"timeout 30 ssh {ssh_opts} -i /etc/test-key-1 nixos@localhost echo ok"
        )

    with subtest("both_keys: conf key also works independently"):
        both_keys.succeed(
            f"timeout 30 ssh {ssh_opts} -i /etc/test-key-2 nixos@localhost echo ok"
        )
  '';
}
