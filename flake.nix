{
  description = "cm5 NixOS Core";

  inputs = {

    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    
    crane.url = "github:ipetkov/crane"; # nix faster cargo build tool

    deploy-rs = { # nix deploy tool
      url = "github:serokell/deploy-rs";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    rkbin = { # newer than nixpkgs' copy; 2-channel needs DDR init v1.20+
      url = "github:rockchip-linux/rkbin";
      flake = false;
    };

  };

  outputs =
    {
      self,
      nixpkgs,
      crane,
      deploy-rs,
      rkbin,
    }:
    let
      os = self.nixosConfigurations.core;
      # Compute modules share one system and deploy target; their images only differ in the
      # boot area: the DDR init and which dts/<name>.dts U-Boot boots.
      computeModulesList = {
        radxa-cm5.hardware.rk3588.fdtfile = "radxa-cm5.dtb";
        cm-rk3588.hardware.rk3588 = {
          fdtfile = "cm-rk3588.dtb";
          ddrSettings."channel mask" = 3; # single x32 chip on CH0
        };
      };
      # Images are named after the commit they were built from, e.g. radxa-cm5-20261030T090353Z-f500f57.img
      # (ISO 8601 commit time in UTC; "-dirty" when built with uncommitted changes).
      version =
        with builtins;
        "${substring 0 8 self.lastModifiedDate}T${substring 8 6 self.lastModifiedDate}Z-${self.shortRev or self.dirtyShortRev or "unknown"}";
    in
    {
      nixosConfigurations.core = nixpkgs.lib.nixosSystem {
        specialArgs = { inherit crane rkbin; };
        modules = [
          ./configuration.nix
          # The commit this was built from, short like the image names: `nixos-version
          # --configuration-revision`. With uncommitted changes it's "<commit>-dirty-<hash of the
          # tree>", so every change makes a different system, and a new generation once deployed.
          {
            system.configurationRevision = self.shortRev or (
              if self ? dirtyShortRev then
                "${self.dirtyShortRev}-${builtins.substring 0 7 (builtins.hashString "sha256" self.narHash)}"
              else null
            );
          }
        ];
      };

      packages.aarch64-linux = nixpkgs.lib.concatMapAttrs (
        name: computeModule:
        let
          build =
            (os.extendModules {
              modules = [
                computeModule
                { image.baseName = "${name}-${version}"; }
              ];
            }).config.system.build;
        in
        {
          "image-${name}" = build.image;
          "loader-${name}" = build.maskromLoader;
          "uboot-${name}" = build.uboot; # to update U-Boot alone (deploys don't touch it)
        }
      ) computeModulesList;
      # Same outputs on the Mac, so `nix build .#<name>` works there (built on the Linux builder).
      packages.aarch64-darwin = self.packages.aarch64-linux;

      # deploy-rs device access configuration
      deploy.nodes.cm5 = {
        hostname = ""; # no default; deploy with --hostname <host-or-ip>
        sshUser = "deploy";
        user = "root"; # through sudo; defaults to sshUser, which can't switch the system
        profiles.system.path = deploy-rs.lib.aarch64-linux.activate.nixos os;
      };
    };
}
