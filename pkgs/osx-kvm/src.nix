# Pinned checkout of kholia/OSX-KVM.
#
# The revisions and NAR hashes below capture the current upstream checkout
# (main repository plus the resources/OcBinaryData git submodule as recorded
# in that checkout), so builds are reproducible and tamper-evident.
#
# The submodule is fetched separately (not with fetchSubmodules) because git
# submodule cloning inside a fixed-output derivation is unreliable, while
# plain GitHub tarballs are not.
#
# To update to a newer upstream commit, run:
#
#     nix run .#update-osx-kvm
#
# or manually:
#
#     rev=$(git ls-remote https://github.com/kholia/OSX-KVM HEAD | cut -f1)
#     sub=$(git ls-remote https://github.com/kholia/OSX-KVM "$rev" \
#         | ... submodule rev from the tree ...)
{
  fetchFromGitHub,
}:

{
  # kholia/OSX-KVM itself.
  osx-kvm = fetchFromGitHub {
    owner = "kholia";
    repo = "OSX-KVM";
    rev = "4c378a4b5e0b219783683012bec680325eb40719";
    hash = "sha256-BmMWWGkNtZwEH9utoc3Mj5gGCjlgIicGsTEPxAxG7hw=";
  };

  # The resources/OcBinaryData submodule at the revision recorded by the
  # checkout above (needed to rebuild OpenCore/OpenCore.qcow2).
  ocBinaryData = fetchFromGitHub {
    owner = "acidanthera";
    repo = "OcBinaryData";
    rev = "e74e533d8f89c1d5014cfb47c185502bf415741f";
    hash = "sha256-B5CABp0Y2dAVuw7185suaUuryl3iII4QNBVBttivQ7Y=";
  };
}
