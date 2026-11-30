# Rockchip's BSP ("vendor") kernel as Armbian maintains it for RK35xx boards: the 6.12 rkr1.1 SDK
# release, Rockchip's newest, with their own drivers (Arm's kbase GPU driver for libmali, RKNPU)
# and 6.12's mainline GPU driver, panthor 1.0 (mainline 7.3 has 1.9).
{
  lib,
  buildLinux,
  fetchFromGitHub,
  fetchurl,
  gcc14Stdenv,
  ... # what NixOS overrides kernels with (features, kernelPatches, ...)
}@args:

let
  # Armbian's config for this tree (their `vendor-next` kernel), which builds kbase (MALI_VALHALL),
  # panthor and RKNPU together.
  armbianConfig = fetchurl {
    url = "https://raw.githubusercontent.com/armbian/build/18098ffd5a834bec79e14c7c829b059e851384b3/config/kernel/linux-rk35xx-vendor-next.config";
    hash = "sha256-I/ak2p+qSvHMBwH7GxegkM5aiMs8C7x+ccXkWekoUZw=";
  };
in
buildLinux (args // {
  version = "6.12.81";
  modDirVersion = "6.12.81";
  src = fetchFromGitHub {
    owner = "armbian";
    repo = "linux-rockchip";
    rev = "996d72489207eaf9807bab6cc0d4e205b5fac5b9"; # rk-6.12-rkr1.1, 2026-11-11
    hash = "sha256-gZnpU5B8rwE+TQNacQZBPS808KjVnTVXidp6c3eo6Y4=";
  };
  # Armbian builds it with Debian trixie's GCC 14, and RKNPU is built with -Werror.
  stdenv = gcc14Stdenv;
  # Armbian's file is a defconfig outside the tree: kbuild takes it as KCONFIG_ALLCONFIG.
  defconfig = "alldefconfig KCONFIG_ALLCONFIG=${armbianConfig}";
  # Armbian's choices plus the ones below, not nixpkgs' config for its own kernels.
  enableCommonConfig = false;
  autoModules = false;
  ignoreConfigErrors = true;
  structuredExtraConfig = with lib.kernel; {
    WERROR = no; # set by Armbian; a newer compiler than theirs warns about more
    # As on the mainline branch: no debug info or BTF, 1000 Hz ticks, no wireless. Audio stays:
    # Rockchip's camera decoders (NVP6188, TechPoint) call ALSA without depending on it.
    DEBUG_INFO_NONE = yes;
    HZ_1000 = yes;
    WLAN = no;
    WIRELESS = no;
    BT = no;
    # NixOS installs firmware zstd-compressed (panthor's CSF firmware among it).
    FW_LOADER_COMPRESS_ZSTD = yes;
  };
})
