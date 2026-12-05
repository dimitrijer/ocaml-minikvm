{ sources ? import ./sources.nix
, system ? builtins.currentSystem
}:

import sources.nixpkgs {
  inherit system;
  config = { };
}
