{ config, lib, pkgs, modulesPath, crane, ... }:

let
  craneLib = crane.mkLib pkgs;
  app = craneLib.buildPackage { src = craneLib.cleanCargoSource ./app; };
  # systemd opens /dev/console for each status line and closes it again. On the last close the
  # kernel waits for the UART to drain (whole ticks) and shuts the port down; the next line sets it
  # up again. A process holding the console open from the start skips both.
  holdConsole = {
    wantedBy = [ "sysinit.target" ];
    unitConfig = { DefaultDependencies = false; IgnoreOnIsolate = true; };
    serviceConfig = { ExecStart = "${pkgs.coreutils}/bin/sleep infinity"; StandardOutput = "file:/dev/console"; };
  };

in {
  imports = [
    ./modules/rk3588-boot.nix
    ./modules/rk3588-vendor.nix # blob-6.12: the vendor kernel and drivers, over the mainline setup below
    # Faster activation: /etc as an overlay image and users from userborn instead of perl scripts.
    # It also fails the build if anything in the system depends on perl.
    "${modulesPath}/profiles/perlless.nix"
    (lib.mkAliasOptionModule [ "networking" "defaultHostName" ] [ "networking" "hostName" ])
  ];
  # The initrd hands over to the system with nixos-init (one Rust binary) instead of running the
  # bash activation scripts; it builds on perlless' /etc overlay and userborn.
  system.nixos-init.enable = true;

  nixpkgs.hostPlatform = "aarch64-linux";
  # Don't pin this nixpkgs on the board (/etc/nix/registry.json and NIX_PATH): its 53,000 small
  # files take ~470 MiB of the image, and deploy-rs doesn't use it.
  nixpkgs.flake = { setFlakeRegistry = false; setNixPath = false; };
  # The 26.05 default kernel (6.18) predates the CM5 device tree. nixpkgs' config builds every
  # driver for every arm64 board; this one leaves out what the product doesn't use yet.
  boot.kernelPackages = pkgs.linuxPackagesFor (
    pkgs.linux_latest.override {
      # nixpkgs sets options inside the subsystems turned off below; skip those instead of failing.
      ignoreConfigErrors = true;
      structuredExtraConfig =
        with lib.kernel;
        {
          # Set up the page structs for memory above 4 GiB on all cores once they're up, instead
          # of on one core before the kernel's clock starts (memory below 4 GiB is always done early).
          DEFERRED_STRUCT_PAGE_INIT = yes;
          # Closing the serial console waits for it to drain in whole ticks, and systemd does that
          # for every status line: ~6 ms per line at the default 250 Hz, ~1.5 ms at 1000 Hz.
          HZ_1000 = yes;
          # Headless with fixed RAM: no virtual consoles (64 tty devices and a login on HDMI) and
          # no memory hotplug (a device per 128 MiB of RAM for udev to coldplug).
          VT = no;
          MEMORY_HOTPLUG = lib.mkForce no;
          # The heaviest driver subsystems (USB stays). DRM stays for the GPU (panthor); its display
          # drivers don't probe with those nodes disabled in dts/.
          SOUND = no;
          WLAN = no;
          WIRELESS = no;
          BT = no;
          # Media: USB cameras (UVC webcams); no TV tuners, capture cards or SDR.
          MEDIA_SUPPORT_FILTER = yes;
          MEDIA_DIGITAL_TV_SUPPORT = lib.mkForce no;
          MEDIA_ANALOG_TV_SUPPORT = lib.mkForce no;
          MEDIA_PCI_SUPPORT = lib.mkForce no;
          MEDIA_SDR_SUPPORT = no;
          INFINIBAND = lib.mkForce no;
          SCSI_LOWLEVEL = lib.mkForce no; # host adapters; USB storage only needs the SCSI core
          STAGING = lib.mkForce no;
          PCI_ENDPOINT_TEST = no; # a test driver that matches the SoC's own PCIe root port
          # No debug info or BTF: 8 MB of the kernel U-Boot loads, used only by BPF tracing tools.
          # A build with it also needs more scratch space than the Mac's Linux builder has.
          DEBUG_INFO_NONE = yes;
          DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT = lib.mkForce unset;
          # No function tracing: the kernel no longer turns tens of thousands of function-entry hooks
          # into no-ops at boot, before its clock starts. Tracepoints, kprobes and perf still work.
          FUNCTION_TRACER = lib.mkForce no;
          STACK_TRACER = lib.mkForce no; # selects FUNCTION_TRACER
        }
        # Rockchip is the only platform left.
        // lib.genAttrs (map (p: "ARCH_${p}") [
          "ACTIONS" "AIROHA" "ALPINE" "APPLE" "ASPEED" "AXIADO" "BCM" "BERLIN" "BITMAIN"
          "BLAIZE" "BST" "CIX" "EXYNOS" "HISI" "INTEL_SOCFPGA" "K3" "KEEMBAY" "LG1K" "MA35"
          "MEDIATEK" "MESON" "MICROCHIP" "MMP" "MVEBU" "NPCM" "NXP" "PENSANDO" "QCOM" "REALTEK"
          "RENESAS" "SEATTLE" "SOPHGO" "SPRD" "STM32" "SUNXI" "SYNQUACER" "TEGRA"
          "THUNDER" "THUNDER2" "UNIPHIER" "VEXPRESS" "VISCONTI" "XGENE" "ZYNQMP"
        ]) (_: no);
    }
  );
  # Load the eMMC block and Ethernet drivers as soon as the initrd starts: its udev only sets up
  # block and network devices (below), so it doesn't load drivers itself.
  boot.initrd.kernelModules = [ "mmc_block" "dwmac_rk" ];
  # The whole kernel log on the serial console, not only warnings. The UART driver prints it from
  # its own thread, so the kernel doesn't wait for it.
  boot.consoleLogLevel = 7;
  boot.kernelParams = [
    # The serial console (kernel log, systemd's status, login prompt). Without virtual consoles
    # (VT = no) the device tree's stdout-path no longer selects it: the kernel first tries the 8250
    # console as a default, which sets its port to 0, so ttyS2 never matches.
    "console=ttyS2,1500000n8"
    # Print from the kernel's first instruction, not ~1.3 s later when the UART driver loads. That
    # part prints synchronously: ~0.1 s of boot time at 1.5 Mbaud.
    "earlycon"
    # Fixed terminal type and size for the serial console and its login prompt. Otherwise systemd
    # asks the terminal and, with nothing attached to answer, waits ~1.3 s at boot. 120x40 suits
    # most TUIs; in a smaller window, run `stty rows R cols C` after logging in.
    "systemd.tty.term.console=xterm-256color"
    "systemd.tty.rows.console=40"
    "systemd.tty.columns.console=120"
    "systemd.tty.term.ttyS2=xterm-256color"
    "systemd.tty.rows.ttyS2=40"
    "systemd.tty.columns.ttyS2=120"
    # Repair whatever fsck finds instead of stopping at the initrd's emergency shell, which is
    # locked (no one could log in to fix it).
    "fsck.repair=yes"
    # systemd holds back mount jobs while it rate-limits mount events (5 a second by default). The
    # services' credential mounts used that up, delaying /sysroot, /sysroot/etc and /run/wrappers.
    "SYSTEMD_DEFAULT_MOUNT_RATE_LIMIT_BURST=50"
    # Boot at full CPU speed; cpufreq-schedutil below hands over once booted.
    "cpufreq.default_governor=performance"
    # The LED's heartbeat trigger registers after the LED driver probes, so the probe looks for a
    # trigger module and waits ~0.45 s for the initramfs to unpack, holding up every later driver.
    # Probing it in the background lets the rest of the kernel carry on.
    "driver_async_probe=leds-gpio"
    # Temporary: per-initcall timings in dmesg, to decide what a custom kernel config should cut.
    "initcall_debug"
    "log_buf_len=4M"
  ];
  # The initrd's copy stays through its shutdown (IgnoreOnIsolate) until the switch to the real root
  # ends it. It has its own name: a unit still running then carries over to the real root's systemd.
  systemd.services.hold-console = holdConsole;
  boot.initrd.systemd.services.hold-console-initrd = holdConsole;
  # No BPF among the kernel's security modules: systemd then skips loading its BPF program for
  # RestrictFileSystems= at startup, and that setting isn't enforced.
  security.lsm = lib.mkForce [ "landlock" "yama" ];
  # Smaller initrd: only the modules this board boots with, no TPM2 or LVM support. The SD image
  # turns on drivers for every board (enableAllHardware).
  boot.initrd.includeDefaultModules = false;
  boot.initrd.systemd.tpm2.enable = false;
  services.lvm.enable = false;
  hardware.enableAllHardware = lib.mkForce false;
  # Firmware only for USB devices (USB-Ethernet and USB-serial adapters) and the GPU (panthor's
  # Mali CSF firmware): the files those drivers can request, ~2.4 MiB instead of all of
  # linux-firmware's 870.
  hardware.firmware = [
    (pkgs.runCommand "usb-gpu-firmware" { nativeBuildInputs = [ pkgs.kmod ]; } ''
      cd ${pkgs.linux-firmware}/lib/firmware
      for ko in $(find ${config.boot.kernelPackages.kernel.modules}/lib/modules -name '*.ko*'); do
        modinfo $ko | awk -v ko=$ko '/^alias: +usb:/ || ko ~ /\/drivers\/usb\/|\/panthor\.ko/ { want = 1 }
          /^firmware:/ { fw[$2] } END { if (want) for (f in fw) print f }'
      done | while read -r f; do
        if [ -e "$f" ]; then install -Dm444 "$f" "$out/lib/firmware/$f"; fi
      done
    '')
  ];
  # The GPU (Mali-G610): Mesa's panfrost (OpenGL ES/EGL), PanVK (Vulkan) and Rusticl (OpenCL) in
  # /run/opengl-driver; each framework loads the one for its API. Rusticl only runs on panfrost
  # when RUSTICL_ENABLE names it (also set for the app below).
  hardware.graphics = {
    enable = true;
    extraPackages = [ pkgs.mesa.opencl ]; # Rusticl: doubles Mesa's closure to ~2 GiB (clang, libclc)
  };
  environment.variables.RUSTICL_ENABLE = "panfrost";
  # Full clocks for benchmarking: the GPU, and the NPU where its driver scales it (the vendor
  # kernel's RKNPU; mainline 7.3's rocket has no devfreq), at their top OPP whenever they're busy;
  # they still power down when idle. Their drivers' own governors stay low under bursty loads.
  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="devfreq", KERNEL=="fb000000.gpu*|fdab0000.npu", ATTR{governor}="performance"
  '';
  # `sudo gpu-mon`: once a second, the GPU's and the NPU's clock as devfreq set it and its cap
  # (lowered when throttling, from 85 °C), their temperatures and whether the GPU is powered, plus
  # the GPU clock's real rate: mainline runs the GPU core on the clock controller's clk_gpu (a PLL,
  # named, divided down), the vendor kernel on TF-A's SCMI clock (a PVTPLL). Root: rates are in debugfs.
  environment.systemPackages = [
    (pkgs.writeShellApplication {
      name = "gpu-mon";
      text = ''
        shopt -s nullglob
        g=$(echo /sys/class/devfreq/fb000000.gpu*) n=/sys/class/devfreq/fdab0000.npu c=/sys/kernel/debug/clk
        v() { cat "$1" 2>/dev/null || echo -; } # a sysfs or debugfs value, - if there's none
        mhz() { if [ -e "$1" ]; then echo $(($(cat "$1") / 1000000)); else echo -; fi; }
        temp() {
          for z in /sys/class/thermal/thermal_zone*; do
            if [ "$(cat "$z/type")" = "$1" ]; then t=$(cat "$z/temp"); printf '%d.%d' $((t / 1000)) $((t % 1000 / 100)); fi
          done
        }
        while :; do
          printf '%s  gpu %4s cap %4s MHz (clk_gpu %s %s, scmi %s) %s °C %s  npu %4s cap %4s MHz %s °C\n' "$(date +%T)" \
            "$(mhz "$g/cur_freq")" "$(mhz "$g/max_freq")" "$(mhz "$c/clk_gpu/clk_rate")" "$(v "$c/clk_gpu_src/clk_parent")" \
            "$(mhz "$c/scmi_clk_gpu/clk_rate")" "$(temp gpu-thermal)" "$(v "$g/device/power/runtime_status")" \
            "$(mhz "$n/cur_freq")" "$(mhz "$n/max_freq")" "$(temp npu-thermal)"
          sleep 1
        done
      '';
    })
  ];
  # lz4 instead of zstd: the initrd is 6 MB larger but unpacks much faster. Without the LED stall,
  # zstd's 0.5 s unpack is what the kernel would wait on before starting the initrd.
  boot.initrd.compressor = pkgs: lib.getExe pkgs.lz4; # the "lz4" preset points at lz4's dev output, which has no binary
  boot.initrd.compressorArgs = [ "-l" "-9" ]; # -l: the legacy lz4 format the kernel reads
  # Once the kernel finds the root filesystem damaged, stop writing so the damage doesn't spread;
  # the next boot's fsck (fsck.repair above) repairs it.
  fileSystems."/".options = [ "errors=remount-ro" ];
  # The initrd's udev only sets up block and network devices; stage 2 sets up every device anyway.
  # A full pass here took 3.1 s of CPU and may be what stalls the initrd for 0.5 s.
  boot.initrd.systemd.services.systemd-udev-trigger.serviceConfig.ExecStart = [
    ""
    "-udevadm trigger --type=devices --action=add --subsystem-match=block --subsystem-match=net"
  ];
  # Every dts/<name>.dts, built against the kernel's sources. U-Boot boots the one named by
  # hardware.rk3588.fdtfile, so all compute modules share this system.
  hardware.deviceTree.dtbSource = pkgs.runCommandCC "dtbs" { nativeBuildInputs = [ pkgs.dtc ]; } ''
    tar xf ${config.boot.kernelPackages.kernel.src} --strip-components=1 \
      --wildcards --no-wildcards-match-slash '*/include' '*/arch/arm64/boot/dts'
    mkdir $out
    for dts in ${./dts}/*.dts; do
      $CC -E -nostdinc -Iinclude -Iarch/arm64/boot/dts -undef -D__DTS__ -x assembler-with-cpp $dts |
        dtc -I dts -O dtb -@ -o $out/$(basename $dts .dts).dtb
    done
  '';

  networking.defaultHostName = "cm5";
  # cm5 default, subsequent devices on the same network will have -1, -2, etc. appended to the hostname.
  services.avahi = {
    enable = true;
    publish.enable = true;
    publish.addresses = true;
  };
  # systemd-networkd starts DHCP the moment the link is up; nothing waits for the lease.
  networking.useNetworkd = true;
  # The initrd already sets the Ethernet link up (no addresses), so the PHY's ~3 s of gigabit
  # autonegotiation overlaps the rest of the boot; networkd takes the link over for DHCP.
  boot.initrd.systemd.network = {
    enable = true;
    wait-online.enable = false;
    networks.ethernet = {
      matchConfig.Type = "ether";
      networkConfig.LinkLocalAddressing = "no";
    };
  };
  # NixOS adds these with initrd networkd, but without addresses there's nothing to resolve, and
  # D-Bus is only there for networkctl; networkd runs without it.
  boot.initrd.services.resolved.enable = false;
  boot.initrd.systemd.dbus.enable = false;
  # The firewall loads as one nftables ruleset instead of many iptables calls. networkd doesn't wait
  # for it, so nothing guarantees it's loaded before the network is up.
  networking.nftables.enable = true;
  systemd.services.nftables.before = lib.mkForce [ "shutdown.target" ];
  services.openssh = {
    enable = true;
    # Keys only: the passwords below are for console logins.
    settings.PasswordAuthentication = false;
    settings.KbdInteractiveAuthentication = false;
  };

  # Headless: no login prompt on HDMI and no logrotate config check at boot. NixOS's getty.target
  # wants autovt@tty1, an alias of getty@tty1, so that's the name to mask. (console.enable = false
  # would also remove the serial login prompt.)
  systemd.services."autovt@tty1".enable = false;
  systemd.services.logrotate-checkconf.enable = false;
  # oomd kills the service under the most memory pressure once system.slice stays above 80%,
  # before the whole system stalls; the app restarts (Restart=always) if it's the one.
  systemd.oomd.enableSystemSlice = true;
  # Compressed swap in RAM (half of it, zstd), never written to the eMMC: idle app memory gets
  # compressed instead of the kernel evicting program code, and pressure builds gradually enough
  # for oomd to act.
  zramSwap.enable = true;
  # Swapping to zram is cheap, so prefer it over evicting program code the kernel would have to
  # re-read from the eMMC (100 weighs the two equally; the maximum is 200).
  boot.kernel.sysctl."vm.swappiness" = 150;

  # Hand CPU frequency scaling back to schedutil once booted.
  systemd.services.cpufreq-schedutil = {
    wantedBy = [ "multi-user.target" ];
    after = [ "multi-user.target" ];
    serviceConfig.Type = "oneshot";
    script = "echo schedutil | tee /sys/devices/system/cpu/cpufreq/policy*/scaling_governor";
  };

  users.users.root.initialPassword = "root";
  users.users.deploy = {
    isNormalUser = true;
    initialPassword = "deploy";
    extraGroups = [ "wheel" ]; # deploy-rs activates as root through sudo
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAWN8FrD/kX6O+Ss4ksODDKwOOEsQQGfpkmsvzSPjnpD antho@Anthonys-MacBook-Pro.attlocal.net-thor-deploy"
    ];
  };
  security.sudo.wheelNeedsPassword = false;
  nix.settings.trusted-users = [ "root" "deploy" ]; # accept deploy-rs's unsigned store paths
  nix.settings.experimental-features = [ "nix-command" "flakes" ]; # `nix shell` etc. on the board
  # The serial login prompt's greeting, with the running generation and the commit it was built
  # from. The generation is only known once deployed, so this writes /run/issue (agetty reads it
  # after /etc/issue, now off) before the prompt, and again whenever a deploy switches the system.
  environment.etc.issue.enable = false;
  systemd.services.issue = {
    wantedBy = [ "multi-user.target" ];
    wants = [ "getty-pre.target" ];
    before = [ "getty-pre.target" ];
    path = [ "/run/current-system/sw" ]; # the switched-to system's tools, even from the old unit
    serviceConfig.Type = "oneshot";
    script = ''
      gen=$(nixos-generation)
      cat > /run/issue <<EOF

      \e[1;32m<<< Welcome to NixOS $(nixos-version | cut -d' ' -f1) gen ''${gen:-?}, commit $(nixos-version --configuration-revision) (\m) >>>\e[0m

      EOF
    '';
  };
  systemd.paths.issue = {
    wantedBy = [ "multi-user.target" ];
    pathConfig.PathChanged = "/run/current-system";
  };

  systemd.services.app = {
    wantedBy = [ "multi-user.target" ];
    # Starts as soon as systemd does: the initrd has already mounted / and /etc, and the other
    # local mounts (/run/wrappers) held it back ~0.9 s. Revisit if the app needs devices, D-Bus,
    # the network or another mount at startup.
    unitConfig.DefaultDependencies = false;
    conflicts = [ "shutdown.target" ];
    before = [ "shutdown.target" ];
    environment.RUSTICL_ENABLE = "panfrost"; # OpenCL on the GPU (hardware.graphics above)
    serviceConfig = {
      ExecStart = "${app}/bin/app";
      DynamicUser = true;
      Restart = "always";
      MemorySwapMax = 0; # keep the app's memory out of zram: no decompression stalls
    };
  };

  system.stateVersion = "26.05";
}
