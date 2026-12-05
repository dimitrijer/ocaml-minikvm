{ pkgs ? import ./nix { } }:

let
  inherit (pkgs) oxcamlPackages;
in
pkgs.mkShell {
  packages = with oxcamlPackages; [
    ocaml
    dune_3
    findlib
    core
    async
    core_unix
    ppx_jane
  ];
}