{ pkgs ? import <nixpkgs> { } }:

pkgs.mkShell {
  packages = with pkgs; [
    ocaml
    dune_3
    binutils
  ];

  shellHook = ''
    echo "ocaml-kvm dev shell: $(ocaml -version), dune $(dune --version)"
    echo "build:   dune build"
    echo "demo:    dune exec src/main.exe -- run"
  '';
}