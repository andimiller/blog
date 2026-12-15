{ pkgs ? import <nixpkgs> {} }:



let
  tex = (pkgs.texlive.combine {
    inherit (pkgs.texlive) scheme-basic
      xcolor booktabs etoolbox footnotehyper xurl bookmark upquote csquotes sectsty;
  });
  # python 3.14's regex build is broken in nixpkgs (dateparser fails to import)
  python = (pkgs.python312.withPackages(py: [
    py.panflute
    py.parsy
    py.dateparser
  ]));
in
pkgs.mkShell {

  packages = [ python tex pkgs.pandoc pkgs.zlib pkgs.gcc pkgs.haskellPackages.pandoc pkgs.haskellPackages.cabal-install pkgs.ghc pkgs.pkg-config pkgs.coursier pkgs.haskellPackages.pandoc-plot pkgs.graphviz pkgs.qrencode pkgs.mermaid-cli ];

  inputsFrom = [ ];
}
