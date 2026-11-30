# RK3588 boot chain: Rockchip's DDR init (optionally re-parameterised), mainline U-Boot
# and open TF-A, written into an image for maskrom flashing with rkdeveloptool.
{
  config,
  lib,
  pkgs,
  modulesPath,
  rkbin,
  ...
}:

let
  ddr = pkgs.callPackage ../pkgs/rk3588-ddr.nix {
    inherit rkbin;
    settings = config.hardware.rk3588.ddrSettings;
  };
  # U-Boot's variables (its environment) sit in the padding between the loader (it ends near
  # 0x3d000) and U-Boot proper at 8 MiB, in two copies so a power cut while saving leaves one
  # intact. Writing U-Boot resets them, so a new U-Boot's defaults always apply.
  env = { offset = "0x3f8000"; redund = "0x3f0000"; size = "0x8000"; };
  # fw_printenv/fw_setenv alone: nixpkgs' ubootTools brings 240 MiB of Python and TLS libraries.
  fwEnv = pkgs.buildUBoot {
    defconfig = "tools-only_defconfig";
    extraMakeFlags = [ "envtools" ];
    installDir = "$out/bin";
    filesToInstall = [ "tools/env/fw_printenv" ];
    postInstall = "ln -s fw_printenv $out/bin/fw_setenv"; # one program; it acts on its name
    extraMeta.platforms = [ "aarch64-linux" ];
  };
  # The newest generation number of a system (default: the running one); a specialisation counts as
  # its generation. deploy-rs's profile links point at a wrapper of symlinks to the system, so this
  # compares what their init resolves to.
  nixosGeneration = pkgs.writeShellApplication {
    name = "nixos-generation";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      shopt -s nullglob
      init=$(readlink -f "''${1:-/run/current-system}/init")
      for l in /nix/var/nix/profiles/system-*-link; do
        for s in "$l" "$l"/specialisation/*; do
          if [ "$(readlink -f "$s/init")" = "$init" ]; then echo "$l"; fi
        done
      done | sort -V | tail -n 1 | tr -dc 0-9
    '';
  };
  # Mainline U-Boot has no CM5 board; the generic RK3588 target boots eMMC/SD and gives
  # Linux the system's dtbs/<fdtfile> (extlinux FDTDIR).
  uboot = pkgs.buildUBoot {
    defconfig = "generic-rk3588_defconfig";
    # Jonas Karlman's fix, in review upstream: without it SPL may never set the CPU PLLs and the
    # big cores boot Linux at 24 MHz. Drop once it's in a U-Boot release.
    extraPatches = [
      (pkgs.fetchpatch {
        url = "https://github.com/flipperdevices/u-boot/commit/94fb5a0582d2411eb81096fbdc490704b385b570.patch";
        hash = "sha256-6xzx/i18IBwrsBO1W2gWNHyH34K8UbgSpZBhRbOlPq8=";
      })
    ];
    # No autoboot countdown (a key held at power-on still stops it), no UEFI boot attempt, eMMC
    # read at HS400 Enhanced Strobe; an SD card still boots before the eMMC. BOOTSTAGE prints a
    # timing report before Linux starts; temporary, to find the ~1 s between TF-A and U-Boot.
    extraConfig = ''
      CONFIG_DEFAULT_FDT_FILE="${config.hardware.rk3588.fdtfile}"
      CONFIG_BOOTDELAY=0
      # CONFIG_BOOTMETH_EFI_BOOTMGR is not set
      CONFIG_MMC_HS400_SUPPORT=y
      CONFIG_MMC_HS400_ES_SUPPORT=y
      CONFIG_BOOTSTAGE=y
      CONFIG_BOOTSTAGE_REPORT=y
      # Rollback (below): variables on the eMMC; while upgrade_available=1 each start is counted and
      # the second runs altbootcmd, which boots good_label. Linux sets both, so the variables are
      # saved once on U-Boot's first boot (preboot) for it to change.
      CONFIG_ENV_IS_IN_MMC=y
      # CONFIG_ENV_IS_NOWHERE is not set
      CONFIG_ENV_REDUNDANT=y
      CONFIG_ENV_OFFSET=${env.offset}
      CONFIG_ENV_OFFSET_REDUND=${env.redund}
      CONFIG_ENV_SIZE=${env.size}
      CONFIG_BOOTCOUNT_LIMIT=y
      CONFIG_BOOTCOUNT_ENV=y
      CONFIG_BOOTCOUNT_BOOTLIMIT=1
      CONFIG_BOOTCOUNT_ALTBOOTCMD="setenv pxe_label_override ''${good_label}; run bootcmd"
      CONFIG_USE_PREBOOT=y
      CONFIG_PREBOOT="if env exists upgrade_available; then true; else setenv upgrade_available 0; saveenv; fi"
    '';
    # The generic board's device tree only advertises HS200 for the eMMC.
    # Devices SPL loads U-Boot with (eMMC, SD, their pins and clocks) are also set up before
    # relocation, where nothing uses them; SPL keeps its own tag (bootph-pre-ram).
    # TF-A starts U-Boot with the MMU and caches off, which made the 1.2 s before relocation run
    # uncached. They now go on in mach_cpu_init() with page tables in a buffer in U-Boot's image (as
    # i.MX8M does); after relocation enable_caches() rebuilds them in the area U-Boot reserves.
    preConfigure = ''
      cat >> arch/arm/dts/rk3588-generic-u-boot.dtsi <<'EOF'
      &sdhci {
        mmc-hs400-1_8v;
        mmc-hs400-enhanced-strobe;
      };
      EOF
      sed -i '/bootph-pre-ram/{n;/bootph-some-ram/d}' arch/arm/dts/rk3588s-u-boot.dtsi
      cat >> arch/arm/mach-rockchip/board.c <<'EOF'

      #include <asm/global_data.h>
      #include <linux/sizes.h>
      DECLARE_GLOBAL_DATA_PTR;

      /* In .data: BSS isn't usable before relocation */
      static u8 early_tlb[SZ_64K] __section(".data") __aligned(SZ_4K);

      int mach_cpu_init(void)
      {
        gd->arch.tlb_addr = (ulong)early_tlb;
        gd->arch.tlb_size = sizeof(early_tlb);
        enable_caches();
        return 0;
      }

      void enable_caches(void)
      {
        dcache_disable();
        gd->arch.tlb_fillptr = 0;
        icache_enable();
        dcache_enable();
      }
      EOF
    '';
    extraMeta.platforms = [ "aarch64-linux" ];
    env = {
      BL31 = "${pkgs.armTrustedFirmwareRK3588}/bl31.elf";
      ROCKCHIP_TPL = "${ddr}";
    };
    filesToInstall = [ "u-boot-rockchip.bin" ];
  };
in
{
  imports = [ "${modulesPath}/installer/sd-card/sd-image.nix" ];

  options.hardware.rk3588 = {
    ddrSettings = lib.mkOption {
      type = with lib.types; attrsOf (either int str);
      default = { };
      description = ''rkbin ddrbin_param.txt values written into the DDR init, e.g. "channel mask" = 3.'';
    };
    fdtfile = lib.mkOption {
      type = lib.types.str;
      description = "Device tree in the system's dtbs that U-Boot boots Linux with.";
    };
  };

  config = {
    # Maskrom loader for `rkdeveloptool db`: Rockchip's recipe (DDR init + usbplug) with our
    # DDR init swapped in. boot_merger is a static x86_64 binary (hence qemu) that writes its
    # temporary files next to itself, so it runs from a writable copy.
    system.build.maskromLoader = pkgs.runCommand "rk3588-loader.bin" { } ''
      ln -s ${rkbin}/bin bin
      install -m644 ${ddr} ddr.bin
      install -m755 ${rkbin}/tools/boot_merger .
      sed -E 's#^(Path1|FlashData)=bin/rk35/rk3588_ddr_.*#\1=ddr.bin#' ${rkbin}/RKBOOT/RK3588MINIALL.ini > loader.ini
      ${pkgs.qemu-user}/bin/qemu-x86_64 ./boot_merger loader.ini
      install -m644 rk3588_loader_*.bin $out
    '';

    system.build.uboot = uboot;

    boot.loader.grub.enable = false;
    boot.loader.generic-extlinux-compatible.enable = true;
    boot.loader.timeout = 0; # no extlinux menu; boot the newest generation straight away

    # Automatic rollback. A deploy (or a switch to a specialisation) makes its system the boot
    # default as a trial: U-Boot boots it once, and if that boot isn't confirmed, boots the entry
    # that was running instead; the system confirms it once it can still be deployed to
    # (boot-trial). A hang from the initrd on ends in a watchdog reset, which counts as a boot, and
    # so does any reboot before the confirmation.
    environment.systemPackages = [ fwEnv nixosGeneration ];
    environment.etc."fw_env.config".text = ''
      /dev/mmcblk0 ${env.offset} ${env.size}
      /dev/mmcblk0 ${env.redund} ${env.size}
    '';
    # Only this system turns the watchdog on (it can't be turned off again), so anything else U-Boot
    # boots is left alone, e.g. a vendor Debian SD card, whose device tree disables it. systemd
    # starts it in the initrd and keeps it fed: a hang from then on resets the board within ~11 s
    # (10 s in the hardware's 24 MHz steps).
    boot.initrd.systemd.settings.Manager.RuntimeWatchdogSec = "10s";
    systemd.settings.Manager.RuntimeWatchdogSec = "10s";
    # An initrd that hasn't switched to the real root within 60 s (stuck, or in its locked emergency
    # shell) reboots. The switch ends this first; IgnoreOnIsolate keeps it through emergency mode.
    boot.initrd.systemd.services.initrd-deadline = {
      wantedBy = [ "sysinit.target" ];
      unitConfig = { DefaultDependencies = false; IgnoreOnIsolate = true; SuccessAction = "reboot-force"; };
      serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep 60";
    };
    # NixOS's extlinux install, then mark the trial (nothing to mark until U-Boot has saved its
    # variables once). good_label is the boot entry running now, in the newest generation that has
    # it: the generation's default, or the specialisation of it that runs.
    system.build.installBootLoader = lib.mkForce (lib.getExe (pkgs.writeShellApplication {
      name = "install-extlinux";
      runtimeInputs = [ fwEnv nixosGeneration ];
      text = ''
        ${config.boot.loader.generic-extlinux-compatible.populateCmd} -d /boot -c "$1"
        fw_printenv -n upgrade_available >/dev/null 2>&1 || exit 0
        gen=$(nixos-generation /run/booted-system) label=default
        [ -n "$gen" ] || exit 0
        for s in /nix/var/nix/profiles/system-"$gen"-link/specialisation/*; do
          if [ "$(readlink -f "$s/init")" = "$(readlink -f /run/booted-system/init)" ]; then label=''${s##*/}; fi
        done
        printf 'upgrade_available 1\nbootcount 0\ngood_label nixos-%s-%s\n' "$gen" "$label" | fw_setenv -s -
      '';
    }));
    # Once a trial generation has booted, confirm it if it can still be deployed to: the SoC's
    # Ethernet has its driver and sshd runs. The cable and the network aren't checked, so being
    # unplugged or without an address never rolls back. Otherwise reboot, and U-Boot falls back.
    # A deploy without a reboot starts this too; booted-system then isn't the new system.
    systemd.services.boot-trial = {
      wantedBy = [ "multi-user.target" ];
      after = [ "multi-user.target" ];
      path = [ fwEnv nixosGeneration config.nix.package ];
      serviceConfig.StandardOutput = "journal+console";
      script = ''
        [ "$(readlink -f /run/booted-system)" = "$(readlink -f /run/current-system)" ] || exit 0
        [ "$(fw_printenv -n upgrade_available 2>/dev/null)" = 1 ] || exit 0
        fail() { echo "boot-trial: $1, rolling back"; exec systemctl reboot; }
        [ -n "$(ls /sys/bus/platform/devices/fe1c0000.ethernet/net 2>/dev/null)" ] || fail "the Ethernet driver didn't load"
        systemctl -q is-active sshd || fail "sshd isn't running"
        # U-Boot fell back, to an older generation or between a generation's default and its
        # specialisation: make what runs the boot default again, and its generation (whole, with
        # its specialisations) the newest one if it's older.
        gen=$(nixos-generation)
        if [ "$gen" != "$(nixos-generation /nix/var/nix/profiles/system)" ]; then
          system=/run/current-system
          [ -z "$gen" ] || system=/nix/var/nix/profiles/system-$gen-link
          nix-env -p /nix/var/nix/profiles/system --set "$(readlink -f $system)"
        fi
        default=$(sed -n '/^LABEL nixos-default$/,/^$/s/.* init=\([^ ]*\).*/\1/p' /boot/extlinux/extlinux.conf)
        if [ "$default" != "$(readlink -f /run/current-system/init)" ]; then
          /run/current-system/bin/switch-to-configuration boot
        fi
        printf 'upgrade_available 0\nbootcount 0\n' | fw_setenv -s -
        echo "boot-trial: confirmed"
      '';
    };

    sdImage = {
      compressImage = false; # rkdeveloptool writes raw images only
      firmwarePartitionOffset = 32; # MiB; U-Boot runs from sector 64 past 8 MiB
      firmwareSize = 1; # MiB; the FAT partition stays empty, U-Boot boots from the root partition
      populateFirmwareCommands = "";
      populateRootCommands = ''
        mkdir -p ./files/boot
        ${config.boot.loader.generic-extlinux-compatible.populateCmd} -c ${config.system.build.toplevel} -d ./files/boot
      '';
      postBuildCommands = "dd if=${uboot}/u-boot-rockchip.bin of=$img bs=4M seek=$((64 * 512))B conv=notrunc";
    };
    # nixpkgs copies the partitions into the image in dd's default 512-byte blocks: ~8 min on the
    # Mac's Linux builder, where each block is a round trip to the Mac's disk. Copy them (and
    # U-Boot, above) in 4 MiB blocks; offsets ending in B are in bytes.
    system.build.image = lib.mkForce (
      config.system.build.sdImage.overrideAttrs (old: {
        buildCommand = lib.replaceStrings [ "seek=$START count=$SECTORS" ] [
          "bs=4M seek=$((START * 512))B count=$((SECTORS * 512))B"
        ] old.buildCommand;
      })
    );
  };
}
