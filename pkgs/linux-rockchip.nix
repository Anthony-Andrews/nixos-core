# Rockchip's BSP ("vendor") kernel as Armbian maintains it for RK35xx boards: the 6.1 rkr7.2 SDK
# release with Rockchip's own drivers (Arm's kbase GPU driver for libmali, RKNPU) and a backport of
# the mainline GPU driver, panthor (1.5; mainline 7.3 has 1.9).
{
  lib,
  buildLinux,
  fetchFromGitHub,
  fetchurl,
  gcc14Stdenv,
  ... # what NixOS overrides kernels with (features, kernelPatches, ...)
}@args:

let
  # Armbian's config for this tree, which builds kbase (MALI_VALHALL), panthor and RKNPU together.
  armbianConfig = fetchurl {
    url = "https://raw.githubusercontent.com/armbian/build/18098ffd5a834bec79e14c7c829b059e851384b3/config/kernel/linux-rk35xx-vendor.config";
    hash = "sha256-z02wPN6NMMxwM6hsyE3NB/Y8MeXuDZebCZvpQISanN8=";
  };
in
buildLinux (args // {
  version = "6.1.172";
  modDirVersion = "6.1.172";
  src = fetchFromGitHub {
    owner = "armbian";
    repo = "linux-rockchip";
    rev = "a0e08036e6c71576b1039325033245bbd90b370b"; # rk-6.1-rkr7.2, 2026-11-26
    hash = "sha256-y9s1MDLt5XH0Nu4Q80n3XpPobiXQNsWyNPfIzG/gDKA=";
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
