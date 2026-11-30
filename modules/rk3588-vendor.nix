# blob-6.1: Rockchip's BSP ("vendor") kernel and the closed drivers boards ship with, to compare
# with the mainline drivers of the mainline-7.3 branch. The GPU runs Arm's kbase driver with
# libmali (Vulkan 1.3, OpenGL ES, OpenCL), built with its debug options on as Rockchip and Armbian
# ship it; the `panthor` specialisation boots the same kernel with the mainline driver's backport
# and Mesa instead (`sudo gpu-driver panthor`, then reboot; a deploy boots kbase again). The
# backport is panthor 1.5, so Mesa leaves out what needs 1.6 and 1.7 (cached CPU mappings,
# device-coherent timestamps); `PANVK_DEBUG=no_wb_mmap` on mainline matches the first. The NPU
# runs Rockchip's RKNPU with their RKNN runtime: the mainline driver (rocket) needs the DRM accel
# framework from Linux 6.2, so there's no 6.1 version of it.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.hardware.rk3588;
  kernel = pkgs.callPackage ../pkgs/linux-rockchip.nix { };
  # Arm's userspace driver for the G610 (DDK g24p0) as Rockchip ships it: one library for Vulkan,
  # OpenGL ES/EGL/GBM and OpenCL. The GBM build has no X11 or Wayland.
  libmali = pkgs.stdenv.mkDerivation {
    pname = "libmali-valhall-g610";
    version = "g24p0";
    src = pkgs.fetchurl {
      url = "https://raw.githubusercontent.com/JeffyCN/mirrors/34f626298b0e8f884545365b66bb47678266e8d7/lib/aarch64-linux-gnu/libmali-valhall-g610-g24p0-gbm.so";
      hash = "sha256-TXy3ah0HPDmk/uNGkuBCKxQh/yWARabO9A6fkUksiaY=";
    };
    dontUnpack = true;
    nativeBuildInputs = [ pkgs.autoPatchelfHook ];
    buildInputs = [ pkgs.libdrm pkgs.stdenv.cc.cc.lib ];
    # The Vulkan and OpenCL loaders' manifests, and the GL libraries' names for `mali-gl`.
    installPhase = ''
      install -Dm755 $src $out/lib/libmali.so
      mkdir -p $out/share/vulkan/icd.d $out/etc/OpenCL/vendors $out/lib/mali-gl
      echo '{"file_format_version": "1.0.0", "ICD": {"library_path": "'$out'/lib/libmali.so", "api_version": "1.3.276"}}' \
        > $out/share/vulkan/icd.d/mali.json
      echo $out/lib/libmali.so > $out/etc/OpenCL/vendors/mali.icd
      for l in libEGL.so.1 libGLESv2.so.2 libgbm.so.1; do ln -s ../libmali.so $out/lib/mali-gl/$l; done
    '';
  };
  # `mali-gl <program>`: run an EGL/OpenGL ES program on libmali instead of Mesa.
  maliGl = pkgs.writeShellScriptBin "mali-gl" ''
    LD_LIBRARY_PATH=${libmali}/lib/mali-gl''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH} exec "$@"
  '';
  # Rockchip's NPU runtime (librknnrt) and its benchmark:
  # `rknn_benchmark model.rknn [input] [loops] [core mask: 1, 2, 4 a core, 7 all three]`.
  rknn = pkgs.stdenv.mkDerivation {
    pname = "rknn";
    version = "2.5.0";
    src = pkgs.fetchFromGitHub {
      owner = "airockchip";
      repo = "rknn-toolkit2";
      rev = "2c723177a94fac65cbc036d722907ddbc91980cf"; # v2.5.0
      sparseCheckout = [
        "rknpu2/runtime/Linux/librknn_api"
        "rknpu2/examples/rknn_benchmark/src"
        "rknpu2/examples/3rdparty/stb"
      ];
      hash = "sha256-FJ1QmfRNAiGjkW8GtCY/pXJAn7gcrPsXRFFq7FmjOtM=";
    };
    nativeBuildInputs = [ pkgs.autoPatchelfHook ];
    buildInputs = [ pkgs.stdenv.cc.cc.lib pkgs.zlib ]; # zlib: cnpy reads .npz inputs
    api = "rknpu2/runtime/Linux/librknn_api";
    bench = "rknpu2/examples/rknn_benchmark/src";
    buildPhase = ''
      $CXX -O2 -std=c++14 -I$api/include -Irknpu2/examples/3rdparty $bench/rknn_benchmark.cpp \
        $bench/cnpy/cnpy.cpp -L$api/aarch64 -lrknnrt -lz -o rknn_benchmark
    '';
    installPhase = ''
      install -Dm755 -t $out/lib $api/aarch64/librknnrt.so
      install -Dm644 -t $out/include $api/include/*.h
      install -Dm755 -t $out/bin rknn_benchmark
    '';
  };
  # `sudo gpu-driver kbase|panthor`: the GPU driver for the next boot.
  gpuDriver = pkgs.writeShellApplication {
    name = "gpu-driver";
    text = ''
      case "''${1:-}" in
        kbase) system=/nix/var/nix/profiles/system ;;
        panthor) system=/nix/var/nix/profiles/system/specialisation/panthor ;;
        *) echo "usage: gpu-driver kbase|panthor (from the next boot; now ${cfg.gpu})" >&2; exit 1 ;;
      esac
      exec "$system/bin/switch-to-configuration" boot
    '';
  };
in
{
  options.hardware.rk3588.gpu = lib.mkOption {
    type = lib.types.enum [ "kbase" "panthor" ];
    default = "kbase";
    description = "GPU driver: Arm's kbase with libmali, or the mainline driver's backport (panthor) with Mesa.";
  };

  config = lib.mkMerge [
    {
      # 6.1 can't mount the /etc overlay (data-only lower layers arrived in 6.5; NixOS wants 6.6),
      # which perlless and nixos-init build on: /etc is generated the classic way, with perl.
      system.etc.overlay.enable = false;
      system.nixos-init.enable = lib.mkForce false;
      system.forbiddenDependenciesRegexes = lib.mkForce [ ];
      # The overlay keeps what's written to /etc in /.rw-etc/upper, the SSH host keys and the machine
      # ID among it: take those, so the board keeps its identity (and deploy-rs its known host key)
      # across the branches.
      system.activationScripts.mainlineIdentity = lib.stringAfter [ "etc" ] ''
        (cd /.rw-etc/upper && cp -a --parents machine-id ssh/ssh_host_* /etc/) 2>/dev/null || true
      '';

      boot.kernelPackages = lib.mkForce (pkgs.linuxPackagesFor kernel);
      boot.initrd.kernelModules = lib.mkForce [ ]; # the eMMC's and the Ethernet's drivers are built in
      # Reboot 10 s after a panic (Armbian's config waits forever): before systemd's watchdog runs,
      # that's what lets U-Boot count the boot and fall back.
      boot.kernelParams = [ "panic=10" ];
      # dts/vendor: the vendor tree's own CM5 device tree, built against it as dts/ is against mainline.
      hardware.deviceTree.dtbSource = lib.mkForce (
        pkgs.runCommandCC "dtbs" { nativeBuildInputs = [ pkgs.dtc ]; } ''
          mkdir $out
          for dts in ${../dts/vendor}/*.dts; do
            $CC -E -nostdinc -I${kernel.src}/include -I${kernel.src}/arch/arm64/boot/dts -undef -D__DTS__ \
              ${lib.optionalString (cfg.gpu == "panthor") "-DGPU_PANTHOR"} -x assembler-with-cpp $dts |
              dtc -I dts -O dtb -@ -o $out/$(basename $dts .dts).dtb
          done
        ''
      );

      specialisation.panthor.configuration.hardware.rk3588.gpu = "panthor";

      environment.systemPackages = [ rknn gpuDriver ];
      # The blob drivers' device nodes: kbase's /dev/mali0 and the DMA heaps both runtimes allocate
      # from. RKNPU is a DRM device here (DRM GEM build): its card node is group video already.
      services.udev.extraRules = ''
        KERNEL=="mali0", GROUP="video", MODE="0660"
        SUBSYSTEM=="dma_heap", GROUP="video", MODE="0660"
      '';
      users.users.deploy.extraGroups = [ "video" ];
    }
    (lib.mkIf (cfg.gpu == "kbase") {
      hardware.graphics.extraPackages = [ libmali ];
      environment.systemPackages = [ maliGl ];
    })
  ];
}
